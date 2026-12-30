const builtin = @import("builtin");

pub const c = @cImport({
    if (builtin.os.tag == .freestanding) {
        @cDefine("_WINT_T", "1");
        @cDefine("wint_t", "unsigned int");
    }
    @cInclude("picohttpparser.h");
});
