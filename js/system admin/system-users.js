import { supabase } from '../supabase-init.js';
import { confirmAction } from '../action-confirmation.js';

let activeRoleName = null;

// --- VIEW NAVIGATION ---[cite: 4]
window.showRolesView = function() {
    activeRoleName = null;
    document.getElementById('roles-view').style.display = 'block';
    document.getElementById('users-view').style.display = 'none';
    document.getElementById('page-title').textContent = 'User Access Control';
    document.getElementById('back-button').style.display = 'none'; // Hide back button on main view
};

// --- USER LOADING ---[cite: 4]
window.loadUsersByRole = async function(roleName) {
    const container = document.getElementById('users-list-container');
    document.getElementById('roles-view').style.display = 'none';
    document.getElementById('users-view').style.display = 'block';
    document.getElementById('page-title').textContent = roleName;
    document.getElementById('back-button').style.display = 'flex'; // Show back button
    
    container.innerHTML = `<p style="text-align:center; padding-top:20px; color:#999;">Fetching ${roleName}s...</p>`;

    activeRoleName = roleName;
    const [{ data, error }, { data: activity, error: activityError }] = await Promise.all([
        supabase.from('users').select('id, name, email, role, is_disabled').ilike('role', roleName),
        supabase.rpc('binsense_user_activity', { p_role: roleName })
    ]);
    if (activeRoleName !== roleName) return;
    if (error || activityError) {
        console.error('User sync failed:', error || activityError);
        container.innerHTML = '<p style="text-align:center; color:#c33;">Unable to load users and account activity.</p>';
        return;
    }

    const activityByUser = new Map(activity.map(item => [item.user_id, item]));
    container.replaceChildren();
    for (const user of data ?? []) {
        const userActivity = activityByUser.get(user.id);
        const card = document.createElement('button');
        card.type = 'button';
        card.className = `white-card selectable account-user-card ${user.is_disabled ? 'user-disabled' : ''}`;
        card.onclick = () => openPermissionModal(user.id, user, userActivity);

        const info = document.createElement('span');
        info.className = 'user-info';
        const name = document.createElement('span');
        name.className = 'user-name';
        name.textContent = user.name || 'User';
        const email = document.createElement('small');
        email.textContent = user.email;
        info.append(name, email);
        card.append(info);

        const badges = {
            inactive: 'Inactive',
            up_for_suspension: '⚠ Up for Suspension',
            suspended: 'Suspended'
        };
        if (badges[userActivity?.status]) {
            const badge = document.createElement('span');
            badge.className = 'account-activity-badge';
            badge.textContent = badges[userActivity.status];
            card.append(badge);
        }
        container.append(card);
    }
};

window.openPermissionModal = function(userId, userData, activity) {
    const modal = document.getElementById('permission-modal');
    const button = document.getElementById('disable-toggle-btn');
    const message = document.getElementById('modal-inactivity-message');
    const lastSignIn = document.getElementById('modal-last-sign-in');
    const accessError = document.getElementById('modal-access-error');
    const exempt = userData.role === 'system administrator';
    const suspended = userData.is_disabled === true;
    const eligible = activity?.status === 'up_for_suspension';
    const useInactivityAction = !exempt && (eligible || suspended);

    document.getElementById('modal-user-name').textContent = userData.name || 'User';
    document.getElementById('modal-user-email').textContent = userData.email;
    document.getElementById('modal-role-badge').textContent = userData.role || 'Citizen';
    message.textContent = eligible
        ? 'This account has gone six consecutive months without signing in and is up for suspension.'
        : suspended ? 'This account is suspended. Reactivate it after verifying the user’s request.'
            : activity?.status === 'inactive' ? 'This account has gone at least 30 days without signing in.' : '';
    lastSignIn.textContent = exempt ? '' : activity?.last_sign_in_at
        ? `Last successful sign-in: ${new Date(activity.last_sign_in_at).toLocaleString('en-PH', { timeZone: 'Asia/Manila' })}`
        : 'Last successful sign-in: Never';
    accessError.textContent = '';
    button.disabled = false;
    button.classList.toggle('active-state', suspended);
    button.textContent = exempt
        ? (suspended ? 'Enable' : 'Disable')
        : (suspended ? 'Reactivate Account' : 'Suspend Account');

    const form = document.getElementById('account-suspension-form');
    const reason = document.getElementById('account-suspension-reason');
    const explanation = document.getElementById('account-suspension-explanation');
    const explanationField = document.getElementById('account-suspension-explanation-field');
    const submit = form.querySelector('[type="submit"]');
    const cancel = document.getElementById('cancel-account-suspension');
    const resetForm = () => {
        form.reset();
        form.hidden = true;
        explanationField.hidden = true;
        explanation.required = false;
        reason.querySelector('[value="inactivity"]').disabled = !eligible;
        button.hidden = false;
        accessError.textContent = '';
    };

    resetForm();
    reason.onchange = () => {
        const needsExplanation = reason.value === 'other';
        explanationField.hidden = !needsExplanation;
        explanation.required = needsExplanation;
        accessError.textContent = '';
    };
    cancel.onclick = () => {
        resetForm();
        button.focus();
    };
    form.onsubmit = async event => {
        event.preventDefault();
        if (submit.disabled) return;
        const text = reason.value === 'other' ? explanation.value.trim() : null;
        if (reason.value === 'other' && !text) {
            accessError.textContent = 'Enter an explanation for this suspension.';
            explanation.focus();
            return;
        }

        submit.disabled = true;
        cancel.disabled = true;
        accessError.textContent = '';
        try {
            const { error } = await supabase.rpc('binsense_suspend_account', {
                p_user_id: userId,
                p_reason: reason.value,
                p_explanation: text
            });
            if (error) throw error;
            window.closeModal();
            if (activeRoleName) window.loadUsersByRole(activeRoleName);
        } catch (error) {
            accessError.textContent = error.message || 'Unable to suspend account.';
        } finally {
            submit.disabled = false;
            cancel.disabled = false;
        }
    };

    button.onclick = async () => {
        if (!exempt && !suspended) {
            button.hidden = true;
            form.hidden = false;
            reason.focus();
            return;
        }

        const confirmed = await confirmAction({
            title: `${button.textContent}?`,
            message: suspended
                ? 'This restores access and restarts the inactivity clock.'
                : 'This blocks BinSense access until a System Administrator reactivates the account.',
            action: button.textContent,
            tone: suspended ? 'info' : 'danger'
        });
        if (!confirmed) return;

        button.disabled = true;
        try {
            const { error } = useInactivityAction
                ? await supabase.rpc('binsense_set_inactivity_suspension', { p_user_id: userId, p_suspend: !suspended })
                : await supabase.from('users').update({ is_disabled: !suspended }).eq('id', userId);
            if (error) throw error;
            window.closeModal();
            if (activeRoleName) window.loadUsersByRole(activeRoleName);
        } catch (error) {
            accessError.textContent = error.message || 'Unable to update account access.';
        } finally {
            button.disabled = false;
        }
    };
    modal.style.display = 'block';
};

window.closeModal = () => document.getElementById('permission-modal').style.display = 'none';

window.exportSystemData = async function() {
    const exportStatus = document.getElementById('export-status');
    const timestampDisplay = document.getElementById('backup-timestamp');
    try {
        const tableNames = ['users', 'bins', 'user_connected_bins', 'bin_history', 'system_logs', 'notifications', 'active_dispatch', 'collection_logs', 'reports', 'feedbacks', 'incident_reports'];
        const results = await Promise.all(tableNames.map(table => supabase.from(table).select('*')));
        const failedResult = results.find(result => result.error);
        if (failedResult) throw failedResult.error;
        const data = Object.fromEntries(tableNames.map((table, index) => [table, results[index].data || []]));
        if (Object.values(data).some(rows => rows.length)) {
            const fileName = `BinSense_Backup_${new Date().toISOString().slice(0,10)}.json`;
            const blob = new Blob([JSON.stringify(data, null, 2)], { type: "application/json" });
            const url = URL.createObjectURL(blob);
            const link = document.createElement("a");
            link.href = url;
            link.download = fileName;
            document.body.appendChild(link);
            link.click();
            document.body.removeChild(link);
            const ts = new Date().toLocaleString();
            if (timestampDisplay) timestampDisplay.innerText = `Last backup: ${ts}`;
            if (exportStatus) {
                exportStatus.style.display = "block";
                setTimeout(() => exportStatus.style.display = "none", 5000);
            }
            localStorage.setItem("BinSense_Last_Export_TS", ts);
        }
    } catch (error) {
        console.error("Export failed:", error);
    }
};

window.restoreSystemData = function() {
    const fileInput = document.getElementById('restore-file-input');
    if (!fileInput || !fileInput.files.length) return;
    const file = fileInput.files[0];
    const reader = new FileReader();
    reader.onload = async function(e) {
        try {
            const importedData = JSON.parse(e.target.result);
            if (!confirm("Overwriting cloud data. Continue?")) return;
            const allowedTables = ['users', 'bins', 'user_connected_bins', 'bin_history', 'system_logs', 'notifications', 'active_dispatch', 'collection_logs', 'reports', 'feedbacks', 'incident_reports'];
            for (const table of allowedTables) {
                if (!Array.isArray(importedData[table]) || importedData[table].length === 0) continue;
                const { error } = await supabase.from(table).upsert(importedData[table]);
                if (error) throw error;
            }
            location.reload(); 
        } catch (error) {
            alert("Invalid backup format.");
        }
    };
    reader.readAsText(file);
};

document.addEventListener('DOMContentLoaded', () => {
    const lastExport = localStorage.getItem("BinSense_Last_Export_TS");
    const timestampDisplay = document.getElementById('backup-timestamp');
    if (lastExport && timestampDisplay) {
        timestampDisplay.innerText = `Last backup: ${lastExport}`;
    }
});

supabase.channel('system-users')
    .on('postgres_changes', { event: '*', schema: 'public', table: 'users' }, () => {
        if (activeRoleName) window.loadUsersByRole(activeRoleName);
    })
    .subscribe();