from tools.uart_read import NAMES, blocks, table


def test_blocks_split_on_empty_line_and_parse_hex():
    lines = ["00=0000000a\r\n", "01=FFFFFFFF\r\n", "\r\n", "00=0000000c\r\n", "\r\n"]
    got = list(blocks(lines))
    assert got == [{0: 10, 1: 0xFFFFFFFF, "_bad": 0}, {0: 12, "_bad": 0}]


def test_malformed_lines_are_counted_not_dropped_silently():
    got = list(blocks(["00=0000000a", "0z=12", "01=000000", "\n"]))
    assert got == [{0: 10, "_bad": 2}]


def test_delta_wraps_at_32_bits():
    out = table({0: 3, "_bad": 0}, NAMES["m3"], prev={0: 0xFFFFFFFE})
    assert "mac_ok" in out and out.rstrip().endswith("+5")


def test_name_lists_match_the_rtl_value_counts():
    # NV in top_m3.v = 13, top_v1.v = 27, top_v2.v = 25 + NB(16) + 2*3*DUMP(5) = 71
    assert [len(NAMES[k]) for k in ("m3", "v1", "m5")] == [13, 27, 71]
