import { confirmAction } from './action-confirmation.js';
import { supabase } from './supabase-init.js';

export async function checkLoginActivity() {
    const { data: activity, error } = await supabase.rpc('binsense_login_activity', {
        p_include_reason: true
    });
    const state = activity?.state;
    const reason = activity?.reason;

    const suspendedForInactivity = state === 'suspended_inactivity';
    const suspended = state === 'suspended' || suspendedForInactivity;

    if (error || !['active', 'welcome_back'].includes(state)) {
        await supabase.auth.signOut({ scope: 'local' });

        if (error || !suspended) {
            throw new Error('Unable to verify account access. Please try again.');
        }

        await confirmAction({
            title: 'Account suspended',
            message: suspendedForInactivity
                ? 'Your account was suspended after six months without signing in. Contact your BinSense System Administrator to restore access.'
                : reason
                    ? `Reason: ${reason}\n\nContact your BinSense System Administrator to restore access.`
                    : 'Contact your BinSense System Administrator for the reason and to restore access.',
            action: 'Back to Sign In',
            cancel: null,
            tone: 'danger'
        });

        throw Object.assign(new Error('Account suspended.'), {
            code: 'binsense_suspension_shown'
        });
    }

    if (state === 'welcome_back') {
        await confirmAction({
            title: 'Welcome back to BinSense',
            message: 'Your account is active again.\n\nAfter six months without signing in, a System Admin may suspend it.',
            action: 'Continue to Dashboard',
            cancel: null,
            tone: 'info',
            icon: '✓'
        });
    }

    return true;
}