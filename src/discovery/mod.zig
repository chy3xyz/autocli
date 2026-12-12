pub const parseYamlAdapter = @import("yaml.zig").parseYamlAdapter;
pub const loadUserAdapters = @import("user.zig").loadUserAdapters;
pub const discoverBuiltinAdapters = @import("builtin.zig").discoverBuiltinAdapters;
pub const listBuiltinAdapters = @import("builtin.zig").listBuiltinAdapters;
pub const findBuiltinAdapter = @import("builtin.zig").findBuiltinAdapter;
pub const listUserAdapters = @import("user.zig").listUserAdapters;
pub const freeAdapterMetaList = @import("user.zig").freeAdapterMetaList;
pub const AdapterMeta = @import("builtin.zig").AdapterMeta;
pub const builtin_adapters = @import("builtin_adapters.zig").adapters;
pub const validateAdapter = @import("validate.zig").validateAdapter;
pub const Report = @import("report.zig").Report;
pub const schema = @import("schema.zig");
pub const loadAdapter = @import("resolve.zig").loadAdapter;
pub const Source = @import("resolve.zig").Source;

// Pull the unit tests of every discovery file into `zig build test`.
test {
    _ = @import("yaml.zig");
    _ = @import("user.zig");
    _ = @import("builtin.zig");
    _ = @import("report.zig");
    _ = @import("schema.zig");
    _ = @import("validate.zig");
    _ = @import("resolve.zig");
}
