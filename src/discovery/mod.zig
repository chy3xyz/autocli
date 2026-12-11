pub const parseYamlAdapter = @import("yaml.zig").parseYamlAdapter;
pub const loadUserAdapters = @import("user.zig").loadUserAdapters;
pub const discoverBuiltinAdapters = @import("builtin.zig").discoverBuiltinAdapters;
pub const listBuiltinAdapters = @import("builtin.zig").listBuiltinAdapters;
pub const findBuiltinAdapter = @import("builtin.zig").findBuiltinAdapter;
pub const listUserAdapters = @import("user.zig").listUserAdapters;
pub const freeAdapterMetaList = @import("user.zig").freeAdapterMetaList;
pub const AdapterMeta = @import("builtin.zig").AdapterMeta;
pub const builtin_adapters = @import("builtin_adapters.zig").adapters;

// Pull the unit tests of every discovery file into `zig build test`.
test {
    _ = @import("yaml.zig");
    _ = @import("user.zig");
    _ = @import("builtin.zig");
}
