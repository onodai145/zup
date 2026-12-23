//! The image worker as a program of its own: the tests start it (`zig build test-image`). `zup` runs the same
//! code when it is started as `zup image-worker`.
const worker = @import("worker.zig");

pub fn main() void {
    worker.run();
}
