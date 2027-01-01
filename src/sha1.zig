// SPDX-License-Identifier: GPL-3.0-only
//! Pure-Zig unrolled FIPS 180-4 SHA-1 implementation for Git object and pack checksums.
const std = @import("std");

const builtin = @import("builtin");

pub const digest_length: usize = 20;
pub const block_length: usize = 64;

inline fn readIntFast(comptime T: type, bytes: *const [@sizeOf(T)]u8, comptime endian: std.builtin.Endian) T {
    const vec: @Vector(@sizeOf(T), u8) = bytes.*;
    const v: T = @bitCast(vec);
    return if (builtin.cpu.arch.endian() == endian) v else @byteSwap(v);
}

inline fn writeIntFast(comptime T: type, bytes: *[@sizeOf(T)]u8, value: T, comptime endian: std.builtin.Endian) void {
    const v: T = if (builtin.cpu.arch.endian() == endian) value else @byteSwap(value);
    const vec: @Vector(@sizeOf(T), u8) = @bitCast(v);
    bytes.* = vec;
}

fn copySmall(dst: []u8, src: []const u8) void {
    std.debug.assert(dst.len == src.len);
    var i: usize = 0;
    const len = dst.len;
    while (len - i >= 8) : (i += 8) {
        dst[i..][0..8].* = src[i..][0..8].*;
    }
    while (i < len) : (i += 1) {
        dst[i] = src[i];
    }
}

const x86_sha_compiled = builtin.cpu.arch == .x86_64 and builtin.zig_backend == .stage2_llvm;
const Backend = enum(u8) { unknown, portable, x86_sha };
var detected_backend = std.atomic.Value(Backend).init(.unknown);

const Cpuid = struct {
    eax: u32,
    ebx: u32,
    ecx: u32,
    edx: u32,
};

fn cpuid(leaf: u32) Cpuid {
    var eax: u32 = undefined;
    var ebx: u32 = undefined;
    var ecx: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("cpuid"
        : [_] "={eax}" (eax),
          [_] "={ebx}" (ebx),
          [_] "={ecx}" (ecx),
          [_] "={edx}" (edx),
        : [_] "{eax}" (leaf),
          [_] "{ecx}" (@as(u32, 0)),
    );
    return .{ .eax = eax, .ebx = ebx, .ecx = ecx, .edx = edx };
}

fn hardwareShaAvailable() bool {
    if (comptime !x86_sha_compiled) return false;
    const cached = detected_backend.load(.seq_cst);
    if (cached != .unknown) return cached == .x86_sha;
    const supported = cpuid(0).eax >= 7 and
        (cpuid(1).ecx & (1 << 9)) != 0 and // SSSE3 byte shuffle.
        (cpuid(7).ebx & (1 << 29)) != 0; // SHA extensions.
    detected_backend.store(if (supported) .x86_sha else .portable, .seq_cst);
    return supported;
}

const Words = @Vector(4, u32);

inline fn shaInstruction(comptime instruction: []const u8, a: Words, b: Words) Words {
    return asm (instruction ++ " %[b], %[out]"
        : [out] "=x" (-> Words),
        : [a] "0" (a),
          [b] "x" (b),
    );
}

inline fn shaRounds(abcd: Words, message: Words, comptime group: usize) Words {
    return asm ("sha1rnds4 %[phase], %[message], %[out]"
        : [out] "=x" (-> Words),
        : [abcd] "0" (abcd),
          [message] "x" (message),
          [phase] "i" (group / 5),
    );
}

// The x86 SHA instructions place A and the earliest message word in the high lane.
// See https://www.intel.com/content/www/us/en/developer/articles/technical/intel-sha-extensions.html
fn compressX86(state: *[5]u32, input: []const u8) void {
    const reverse: @Vector(16, u8) = .{ 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0 };
    var saved: Words = .{ state[3], state[2], state[1], state[0] };
    var saved_e: Words = .{ 0, 0, 0, state[4] };
    var pos: usize = 0;
    while (input.len - pos >= block_length) : (pos += block_length) {
        const block = input[pos..][0..block_length];
        var abcd = saved;
        var previous_abcd = saved;
        var schedule: [4]Words = @splat(@splat(0));
        inline for (0..4) |i| {
            const words = block[i * 16 ..][0..16];
            schedule[i] = asm ("movdqu (%[words]), %[out]; pshufb %[reverse], %[out]"
                : [out] "=&x" (-> Words),
                : [words] "r" (words),
                  [reverse] "x" (reverse),
                : .{ .memory = true });
        }
        inline for (0..20) |group| {
            const slot = group & 3;
            if (group >= 4) {
                const partial = shaInstruction("sha1msg1", schedule[slot], schedule[(slot + 1) & 3]);
                schedule[slot] = shaInstruction("sha1msg2", partial ^ schedule[(slot + 2) & 3], schedule[(slot + 3) & 3]);
            }
            const message = if (group == 0)
                schedule[slot] +% saved_e
            else
                shaInstruction("sha1nexte", previous_abcd, schedule[slot]);
            previous_abcd = abcd;
            abcd = shaRounds(abcd, message, group);
        }
        saved +%= abcd;
        saved_e = shaInstruction("sha1nexte", previous_abcd, saved_e);
    }
    state.* = .{ saved[3], saved[2], saved[1], saved[0], saved_e[3] };
}

pub const Sha1 = struct {
    state: [5]u32,
    buf: [block_length]u8,
    buf_len: usize,
    total_len: u64,
    accelerated: bool,

    pub fn init() Sha1 {
        return .{
            .state = .{
                0x67452301,
                0xEFCDAB89,
                0x98BADCFE,
                0x10325476,
                0xC3D2E1F0,
            },
            .buf = @splat(0),
            .buf_len = 0,
            .total_len = 0,
            .accelerated = hardwareShaAvailable(),
        };
    }

    pub fn update(self: *Sha1, input: []const u8) void {
        if (input.len == 0) return;
        self.total_len +%= input.len;
        var pos: usize = 0;

        if (self.buf_len > 0) {
            const need = block_length - self.buf_len;
            if (input.len < need) {
                copySmall(self.buf[self.buf_len..][0..input.len], input);
                self.buf_len += input.len;
                return;
            }
            copySmall(self.buf[self.buf_len..][0..need], input[0..need]);
            self.compress(&self.buf);
            self.buf_len = 0;
            pos = need;
        }

        const full_end = input.len - (input.len - pos) % block_length;
        if (x86_sha_compiled and self.accelerated) {
            if (pos < full_end) compressX86(&self.state, input[pos..full_end]);
            pos = full_end;
        } else {
            while (pos < full_end) : (pos += block_length) {
                self.compressPortable(input[pos..][0..block_length]);
            }
        }

        const rem = input.len - pos;
        if (rem > 0) {
            copySmall(self.buf[0..rem], input[pos..]);
            self.buf_len = rem;
        }
    }

    pub fn finalResult(self: *Sha1) [digest_length]u8 {
        const bit_len: u64 = self.total_len *% 8;
        self.buf[self.buf_len] = 0x80;
        self.buf_len += 1;

        if (self.buf_len > 56) {
            @memset(self.buf[self.buf_len..block_length], 0);
            self.compress(&self.buf);
            self.buf_len = 0;
        }
        @memset(self.buf[self.buf_len..56], 0);
        writeIntFast(u64, self.buf[56..64], bit_len, .big);
        self.compress(&self.buf);

        var out: [digest_length]u8 = @splat(0);
        inline for (0..5) |i| {
            writeIntFast(u32, out[i * 4 ..][0..4], self.state[i], .big);
        }
        return out;
    }

    pub fn hash(input: []const u8) [digest_length]u8 {
        var ctx = Sha1.init();
        ctx.update(input);
        return ctx.finalResult();
    }

    fn compress(self: *Sha1, block: *const [block_length]u8) void {
        if (comptime x86_sha_compiled) {
            if (self.accelerated) {
                compressX86(&self.state, block);
                return;
            }
        }
        self.compressPortable(block);
    }

    fn compressPortable(self: *Sha1, block: *const [block_length]u8) void {
        var w: [16]u32 = @splat(0);
        inline for (0..16) |i| {
            w[i] = readIntFast(u32, block[i * 4 ..][0..4], .big);
        }

        var a = self.state[0];
        var b = self.state[1];
        var c = self.state[2];
        var d = self.state[3];
        var e = self.state[4];

        inline for (0..20) |i| {
            const wi = if (i < 16) w[i] else blk: {
                const next = std.math.rotl(u32, w[(i - 3) & 15] ^ w[(i - 8) & 15] ^ w[(i - 14) & 15] ^ w[i & 15], 1);
                w[i & 15] = next;
                break :blk next;
            };
            const f = d ^ (b & (c ^ d));
            const temp = std.math.rotl(u32, a, 5) +% f +% e +% 0x5A827999 +% wi;
            e = d;
            d = c;
            c = std.math.rotl(u32, b, 30);
            b = a;
            a = temp;
        }

        inline for (20..40) |i| {
            const wi = std.math.rotl(u32, w[(i - 3) & 15] ^ w[(i - 8) & 15] ^ w[(i - 14) & 15] ^ w[i & 15], 1);
            w[i & 15] = wi;
            const f = b ^ c ^ d;
            const temp = std.math.rotl(u32, a, 5) +% f +% e +% 0x6ED9EBA1 +% wi;
            e = d;
            d = c;
            c = std.math.rotl(u32, b, 30);
            b = a;
            a = temp;
        }

        inline for (40..60) |i| {
            const wi = std.math.rotl(u32, w[(i - 3) & 15] ^ w[(i - 8) & 15] ^ w[(i - 14) & 15] ^ w[i & 15], 1);
            w[i & 15] = wi;
            const f = (b & c) | (d & (b | c));
            const temp = std.math.rotl(u32, a, 5) +% f +% e +% 0x8F1BBCDC +% wi;
            e = d;
            d = c;
            c = std.math.rotl(u32, b, 30);
            b = a;
            a = temp;
        }

        inline for (60..80) |i| {
            const wi = std.math.rotl(u32, w[(i - 3) & 15] ^ w[(i - 8) & 15] ^ w[(i - 14) & 15] ^ w[i & 15], 1);
            w[i & 15] = wi;
            const f = b ^ c ^ d;
            const temp = std.math.rotl(u32, a, 5) +% f +% e +% 0xCA62C1D6 +% wi;
            e = d;
            d = c;
            c = std.math.rotl(u32, b, 30);
            b = a;
            a = temp;
        }

        self.state[0] +%= a;
        self.state[1] +%= b;
        self.state[2] +%= c;
        self.state[3] +%= d;
        self.state[4] +%= e;
    }
};

test "Sha1 matches FIPS 180-4 vectors and std.crypto.hash.Sha1 across boundaries" {
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "", .expected = "\xda\x39\xa3\xee\x5e\x6b\x4b\x0d\x32\x55\xbf\xef\x95\x60\x18\x90\xaf\xd8\x07\x09" },
        .{ .input = "abc", .expected = "\xa9\x99\x3e\x36\x47\x06\x81\x6a\xba\x3e\x25\x71\x78\x50\xc2\x6c\x9c\xd0\xd8\x9d" },
        .{
            .input = "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq",
            .expected = "\x84\x98\x3e\x44\x1c\x3b\xd2\x6e\xba\xae\x4a\xa1\xf9\x51\x29\xe5\xe5\x46\x70\xf1",
        },
    };
    for (cases) |c| {
        const got = Sha1.hash(c.input);
        try std.testing.expectEqualSlices(u8, c.expected, &got);
    }

    // Cross-check chunked updates across 55, 56, 63, 64, 65, 128, 1024 byte boundaries.
    var data: [1024]u8 = undefined;
    for (&data, 0..) |*byte, i| {
        byte.* = @truncate((i *% 37) ^ 0x5a);
    }
    const lengths = [_]usize{ 0, 1, 55, 56, 57, 63, 64, 65, 119, 120, 128, 1024 };
    for (lengths) |len| {
        var std_out: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(data[0..len], &std_out, .{});
        const fast_one = Sha1.hash(data[0..len]);
        try std.testing.expectEqualSlices(u8, &std_out, &fast_one);

        var portable = Sha1.init();
        portable.accelerated = false;
        portable.update(data[0..len]);
        const portable_digest = portable.finalResult();
        try std.testing.expectEqualSlices(u8, &std_out, &portable_digest);

        var ctx = Sha1.init();
        var off: usize = 0;
        while (off < len) {
            const step = @min(len - off, 13);
            ctx.update(data[off..][0..step]);
            off += step;
        }
        const fast_chunked = ctx.finalResult();
        try std.testing.expectEqualSlices(u8, &std_out, &fast_chunked);
    }
}
