//! The same, signed in (with cookies Google won't accept: the checks still run).
mod common;
use common::*;

#[test]
fn timings_signed_in() {
    init();
    take(ytm_ios::ytm_set_cookies(c("SID=x; HSID=x; SAPISID=x; __Secure-3PAPISID=x").as_ptr()));
    for (i, id) in ["dQw4w9WgXcQ", "kJQP7kiw5Fk", "fJ9rUzIMcZQ"].iter().enumerate() {
        let v = time(&format!("signed-in resolve #{i} {id}"), || take(ytm_ios::ytm_resolve_stream(c(id).as_ptr())));
        if v["ok"] != true { println!("TIMING failed: {v}"); }
    }
    print_log();
}
