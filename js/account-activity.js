import { confirmAction } from './action-confirmation.js';
import { supabase } from './supabase-init.js';

export async function checkLoginActivity() {
    const { data: state, error } = await supabase.rpc('binsense_login_activity');
    if (error || !['active', 'welcome_back'].includes(state)) {
        await supabase.auth.signOut({ scope: 'local' });
        if (state !== 'suspended') throw new Error('Unable to verify account access. Please try again.');
        throw new Error('Your account is suspended. Please contact the BinSense System Administrator to reactivate it.');
    }

    if (state === 'welcome_back') {
        await confirmAction({
            title: 'Welcome back to BinSense',
            message: 'It’s been at least 30 days since your last sign-in. Your account is now active again. Accounts that go six consecutive months without a sign-in may be suspended after review by a System Admin.',
            action: 'Continue to Dashboard',
            cancel: null,
            tone: 'info',
            icon: '✓'
        });
    }
}
