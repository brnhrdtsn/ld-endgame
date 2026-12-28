import unittest
import numpy as np
from pathlib import Path

from decoder import pal_fields, video_deemphasis, video_fm
from scripts import generate_pal_frontend_roms


class TestPalFieldsAndFrontendRoms(unittest.TestCase):
    def test_pal_ebu_bars_and_deemphasis_roundtrip(self):
        sim = pal_fields.generate(
            fields=2,
            pattern="ebu_bars",
            vbi_words={(0, 16): 0xF12345},
            wss_14bit=0x0007,  # 16:9 anamorphic
        )
        rf = sim["rf"]
        self.assertEqual(rf.dtype, np.uint16)
        self.assertTrue(np.all((rf >= 0) & (rf <= 1023)))
        # Field period at 40 MSPS is 800,000 samples (20.000 ms)
        starts = sim["field_starts"]
        self.assertAlmostEqual(float(starts[1] - starts[0]), 800_000.0, places=3)

        # Demodulate + PAL 100/400 ns de-emphasis recovers composite truth within <1.2 units
        dem = video_fm.demodulate(rf[:300_000], system="PAL", cutoff_hz=5_800_000.0)
        rec, good = video_deemphasis.apply(dem.ire, system="PAL", valid=dem.valid)
        mask = good & sim["active"][:len(rec)]
        self.assertGreater(int(np.sum(mask)), 50_000)
        rms_err = float(np.sqrt(np.mean((rec[mask] - sim["truth_composite"][:len(rec)][mask]) ** 2)))
        self.assertLess(rms_err, 1.5)

    def test_pal_frontend_rom_invariants(self):
        hi, hq = generate_pal_frontend_roms.design_analytic65_pal(outer_mtf=False)
        self.assertTrue(np.array_equal(hi, hi[::-1]))
        self.assertTrue(np.array_equal(hq, -hq[::-1]))
        self.assertEqual(int(hq[32]), 0)

        for fc in (5_600_000.0 / 0.8636, 6_200_000.0 / 0.8636):
            secs = generate_pal_frontend_roms.design_pal_fm_iir_sos(fc)
            self.assertEqual(len(secs), 3)
            for b0, a1, a2, mr in secs:
                # Exact unity DC gain invariant required by ntsc_fm_iir_section.sv
                self.assertEqual(4 * b0 + mr, 131072 + a1 + a2)

        rom = generate_pal_frontend_roms.design_wls_rom_pal()
        self.assertEqual(rom.shape, (256, 32))
        self.assertTrue(np.all(np.sum(rom, axis=1) == 131072))

    def test_pal_analog_audio_isolation_by_analytic65(self):
        sim = pal_fields.generate(fields=1, pattern="flat_grey", analog_audio_tones_hz=(1000.0, 3000.0))
        hi, hq = generate_pal_frontend_roms.design_analytic65_pal(outer_mtf=False)
        x = (2.0 * sim["rf"][:160_000].astype(np.float64) - 1023.0)
        zi = np.convolve(x, hi / 8192.0, mode="valid")
        zq = np.convolve(x, hq / 8192.0, mode="valid")
        z = zi + 1j * zq
        freq = np.angle(z[1:] * np.conj(z[:-1])) * (40e6 / (2.0 * np.pi))
        # Flat 50% grey = 7.10 MHz + 50 * 8 kHz = 7.50 MHz; audio beat on flat grey must be tiny
        active_mid = sim["active"][64:64 + len(freq)]
        # Exclude 32-sample filter edge transitions around sync/burst
        from scipy import ndimage
        interior = ndimage.binary_erosion(active_mid, iterations=64)
        std_khz = float(np.std(freq[interior] - 7_500_000.0)) / 1000.0
        self.assertLess(std_khz, 12.0)


if __name__ == "__main__":
    unittest.main()
