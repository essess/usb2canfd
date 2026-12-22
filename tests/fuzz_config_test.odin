package tests

import "core:log"
import "core:testing"
import can ".."

// The configuration commands against the adapter. Every value the library accepts must be accepted by the adapter, so
// a BEL here would mean the library's validation is looser than the firmware's. Values the library rejects are never
// sent, so they aren't tested here.

CONFIG_FUZZ_CASES :: 50

@(private = "file")
NOMINAL_PRESETS := [?]u32{5_000, 10_000, 20_000, 33_333, 50_000, 62_500, 75_000, 83_333, 100_000, 125_000, 250_000, 500_000, 800_000, 1_000_000}

@(private = "file")
DATA_PRESETS := [?]u32{1_000_000, 2_000_000, 3_000_000, 4_000_000, 5_000_000}

@(test)
test_fuzz_adapter_accepts_every_value_the_library_allows :: proc(t: ^testing.T) {
    port, _ := adapter_ports()
    if port == "" {
        log.info("SKIP config fuzzing: no adapter found, set USB2CANFD_PORT to run it")
        return
    }
    d, err := can.open(port)
    if err != .None {
        log.errorf("open %s: %v", port, err)
        return
    }
    defer _ = can.close(d)
    defer reset_device(d)

    rejected := 0
    for bps in NOMINAL_PRESETS {
        if e := can.set_nominal_bitrate(d, bps); e != .None {
            rejected += 1
            log.errorf("adapter rejected the %d bit/s preset: %v", bps, e)
        }
    }
    for bps in DATA_PRESETS {
        if e := can.set_data_bitrate(d, bps); e != .None {
            rejected += 1
            log.errorf("adapter rejected the %d bit/s data preset: %v", bps, e)
        }
    }

    rng := Rng{state = 0xC0F1_6000_0000_0003}
    for _ in 0 ..< CONFIG_FUZZ_CASES {
        // Ranges as the library checks them: nominal div 1 to 255, seg1 2 to 255, seg2 2 to 128.
        div := u8(1 + rng_below(&rng, 255))
        seg1 := u8(2 + rng_below(&rng, 254))
        seg2 := u8(2 + rng_below(&rng, 127))
        if e := can.set_nominal_timing(d, div, seg1, seg2); e != .None {
            rejected += 1
            log.errorf("adapter rejected nominal timing %d/%d/%d: %v", div, seg1, seg2, e)
        }

        // Data: div 1 to 32, seg1 1 to 32, seg2 1 to 16.
        ddiv := u8(1 + rng_below(&rng, 32))
        dseg1 := u8(1 + rng_below(&rng, 32))
        dseg2 := u8(1 + rng_below(&rng, 16))
        if e := can.set_data_timing(d, ddiv, dseg1, dseg2); e != .None {
            rejected += 1
            log.errorf("adapter rejected data timing %d/%d/%d: %v", ddiv, dseg1, dseg2, e)
        }

        if e := can.set_standard_filter(d, u32(rng_below(&rng, 0x800)), u32(rng_below(&rng, 0x800))); e != .None {
            rejected += 1
            log.errorf("adapter rejected a standard filter: %v", e)
        }
        if e := can.set_extended_filter(d, u32(rng_below(&rng, 0x2000_0000)), u32(rng_below(&rng, 0x2000_0000))); e != .None {
            rejected += 1
            log.errorf("adapter rejected an extended filter: %v", e)
        }
    }

    testing.expectf(t, rejected == 0, "%d configuration values the library allows were rejected by the adapter", rejected)
    v, verr := can.version(d)
    testing.expect_value(t, verr, can.Error.None)
    delete(v)
}
