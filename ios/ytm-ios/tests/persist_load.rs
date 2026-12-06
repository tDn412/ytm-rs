//! A later launch, or an update installed over the old app: still signed in.
mod common;
use common::*;

#[test]
fn still_signed_in_after_restart() {
    init_persistent();
    assert!(ytm_ios::ytm_is_signed_in(), "the saved sign-in wasn't found after a restart");
    // Signing out forgets it for good.
    take(ytm_ios::ytm_sign_out());
    assert!(!ytm_ios::ytm_is_signed_in());
}
