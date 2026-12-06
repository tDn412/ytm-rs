//! First launch: sign in. `persist_load` runs afterwards, in a new process.
mod common;
use common::*;

#[test]
fn sign_in_is_saved() {
    init_persistent();
    // A leftover from an earlier run would make the next test pass for the wrong reason.
    take(ytm_ios::ytm_sign_out());
    assert!(!ytm_ios::ytm_is_signed_in());
    let r = take(ytm_ios::ytm_set_cookies(c("SID=test; HSID=test; SAPISID=test; __Secure-3PAPISID=test").as_ptr()));
    assert_eq!(r["ok"], true, "{r}");
    assert!(ytm_ios::ytm_is_signed_in());
}
