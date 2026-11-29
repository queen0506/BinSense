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
            message: 'Your account is active again. \nAfter six months without signing in, a System Admin may suspend it.',
            action: 'Continue to Dashboard',
            cancel: null,
            tone: 'info',
            icon: '✓'
        });
    }
}
