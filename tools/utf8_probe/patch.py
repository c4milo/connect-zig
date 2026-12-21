"""Patches stdx's valid.zig with one of the probe's ends: tail16 or tailw. A probe of the branch
claude/u64-count-probe alone, not for main."""
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
variant = sys.argv[2]
text = path.read_text()

old_end = """    const index = blocks_valid(width, form, octets, start) orelse return false;
    if (width == constants.vector_len) return tail_valid(octets, index);
    return tail_valid(octets, blocks_valid(constants.vector_len, form_16, octets, index) orelse return false);
}
"""
assert text.count(old_end) == 1

end_valid = """
/// The probe's end: the last `width` octets as one block, with the octets before it as the block
/// before, in place of the octets after the last block through `Validator`.
fn end_valid(comptime width: usize, comptime form: Form, octets: []const u8, index: usize) bool {
    if (octets.len < width) return tail_valid(octets, index);
    const last = octets.len - width;
    const block = loaded_by(width, form, octets[last..][0..width].*);
    const errors = error_octets(width, form, block_before(width, octets, last), block) | incomplete_octets(width, block);
    return @reduce(.Max, errors) == 0;
}
"""

if variant == "tail16":
    new_end = """    const index = blocks_valid(width, form, octets, start) orelse return false;
    if (width == constants.vector_len) return end_valid(width, form, octets, index);
    return end_valid(constants.vector_len, form_16, octets, blocks_valid(constants.vector_len, form_16, octets, index) orelse return false);
}
""" + end_valid
elif variant == "tailw":
    new_end = """    const index = blocks_valid(width, form, octets, start) orelse return false;
    if (width == constants.vector_len or octets.len >= width) return end_valid(width, form, octets, index);
    return end_valid(constants.vector_len, form_16, octets, blocks_valid(constants.vector_len, form_16, octets, index) orelse return false);
}
""" + end_valid
else:
    raise SystemExit(f"unknown variant {variant}")

path.write_text(text.replace(old_end, new_end))
