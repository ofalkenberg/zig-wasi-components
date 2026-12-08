const bindings = @import("bindings");
const touch = @import("wasi-p3-touch.zig").touch;
const wht = bindings.wasi_http_types;

export fn touch_all(n: u32) usize {
    return touch(bindings, n);
}

pub const wit_exports = struct {
    pub const filter_handler = struct {
        pub fn handle_request(request: wht.types.request) bindings.filter_handler_handle_request_result {
            return .{ .ok = .{ .forward = request } };
        }

        pub fn handle_response(response: wht.types.response) bindings.filter_handler_handle_response_result {
            return .{ .ok = response };
        }
    };
};
