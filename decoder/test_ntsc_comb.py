import unittest
import numpy as np
from decoder.ntsc_comb import separate,filters,RADIUS
from decoder.ntsc_colour import ideal_lines


class CombTests(unittest.TestCase):
    def test_dc_carrier_and_known_flat_bars(self):
        b,_=filters(); n=np.arange(len(b))-RADIUS
        self.assertAlmostEqual(float(b.sum()),0,places=13)
        self.assertAlmostEqual(float(np.sum(b*np.cos(n*np.pi/2))),1,places=13)
        np.testing.assert_allclose(b,b[::-1],atol=1e-15)
        f=ideal_lines(); p=np.ones(8,bool); p[0]=False
        r=separate(f['composite'],np.ones((8,910),bool),p)
        interior=np.zeros((8,910),bool)
        for a in (160,285,410,536,661,787): interior[1:,a:a+70]=True
        self.assertLess(np.max(abs(r.y[interior]-f['y'][interior])),1e-9)
        self.assertLess(np.max(abs(r.c[interior]-f['c'][interior])),1e-9)
        np.testing.assert_allclose((r.y+r.c)[r.valid],f['composite'][r.valid],atol=1e-13)

    def test_vertical_detail_fallback(self):
        f=ideal_lines(pattern='line_detail'); p=np.ones(8,bool)
        a=separate(f['composite'],np.ones((8,910),bool),p)
        c=separate(f['composite'],np.ones((8,910),bool),p,mode='comb2d')
        mask=f['active'].copy(); mask[0]=False
        self.assertLess(np.mean((a.y[mask]-f['y'][mask])**2),np.mean((c.y[mask]-f['y'][mask])**2))
        self.assertLess(a.comb_weight[1:,180:220].max(),.01)

    def test_high_frequency_luma_is_not_assumed_chroma(self):
        x=np.tile(50+20*np.sin(np.arange(910)*np.pi/2),(4,1))
        a=separate(x,np.ones_like(x,bool),np.ones(4,bool))
        mask=a.valid.copy(); mask[0]=False
        self.assertLess(np.max(abs(a.c[mask])),1e-10)
        n=separate(x,np.ones_like(x,bool),np.ones(4,bool),mode='notch')
        self.assertGreater(np.sqrt(np.mean(n.c[mask]**2)),10)

    def test_invalid_support_and_pair_gates(self):
        x=np.tile(50+20*np.sin(np.arange(910)*np.pi/2),(4,1)); good=np.ones_like(x,bool)
        good[1,300]=False; x[1,300]=np.nan
        a=separate(x,good,np.ones(4,bool))
        self.assertFalse(a.valid[1,284:317].any())
        self.assertFalse(a.eligible[1]); self.assertFalse(a.eligible[2])
        self.assertFalse(a.comb_weight[2].any())
        self.assertFalse(a.valid[:,:RADIUS].any()); self.assertFalse(a.valid[:,-RADIUS:].any())
        self.assertTrue(np.isnan(a.y[~a.valid]).all())
        z=separate(x,good,np.zeros(4,bool),mode='comb2d')
        n=separate(x,good,np.zeros(4,bool),mode='notch')
        np.testing.assert_allclose(z.c,n.c,equal_nan=True)

    def test_validation_and_no_mutation(self):
        x=np.full((2,910),50.); good=np.ones_like(x,bool); p=np.ones(2,bool)
        separate(x,good,p)
        self.assertTrue(p.all()); self.assertTrue((x==50).all()); self.assertTrue(good.all())
        with self.assertRaises(ValueError): separate(x[:,:900],good,p)
        with self.assertRaises(ValueError): separate(x,good,p,mode='3d')
        x[0,200]=np.nan
        with self.assertRaises(ValueError): separate(x,good,p)

    def test_colour_only_vertical_ambiguity_is_exposed(self):
        # The same composite samples can describe high-frequency luma or
        # vertically alternating chroma. This heuristic cannot distinguish them.
        c=np.tile(20*np.sin(np.arange(910)*np.pi/2),(4,1))
        result=separate(50+c,np.ones_like(c,bool),np.ones(4,bool))
        mask=result.valid.copy(); mask[0]=False
        self.assertGreater(np.sqrt(np.mean((result.c[mask]-c[mask])**2)),10)
