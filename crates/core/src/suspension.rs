use crate::UserScope;

impl UserScope {
    pub(crate) fn disable(&self) {
        self.accounts.set_active(self.owner, false);
        self.hub.set_account_active(false);
        self.conversations.suspend();
        self.devices.suspend();
        self.browsers.suspend();
    }

    pub(crate) fn enable(&self) {
        self.hub.set_account_active(true);
        self.conversations.resume();
        self.devices.resume();
        self.browsers.resume();
        // A redundant enable must not invalidate active work.
        if !self.is_active() {
            self.accounts.set_active(self.owner, true);
        }
    }
}
