//// How often one caller may ask for something, on this node.

/// Whether `bucket` has been asked for no more than `per_minute` times a
/// minute, counting this time. Always yes where there is no Crossbar.
@external(erlang, "callcenter_api_ffi", "within_limit")
pub fn within(bucket: String, per_minute: Int) -> Bool
