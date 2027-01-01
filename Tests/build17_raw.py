"""Strict Clang replay of the Wide DNG corpus. Optional extra paths are fresh originals."""
import ctypes as ct
import json
import math
import os
from pathlib import Path
import subprocess
import sys
import tempfile

import numpy as np
from build13_host import compile_shaders

manual = Path("anti-gravity/build15/20261231T150101611Z/manual_pull")
usb = Path("anti-gravity/build16/20270101T081100Z/pulled_originals/usb")
archive = [
    manual/"IMG_5500.DNG",
    Path("TestResults/20270101-022418-062/images/wide_raw.dng"),
    manual/"IMG_5501.DNG", manual/"IMG_5502.DNG",
    usb/"20270101-134306-891/images/wide_raw.dng",
    usb/"20270101-143527-563/FF728C56-0BCC-4CA0-8C97-79C69E964BEB/3-0.dng",
]


def parity(a):
    even = a[::2, ::2].sum(dtype='d') + a[1::2, 1::2].sum(dtype='d')
    odd = a[::2, 1::2].sum(dtype='d') + a[1::2, ::2].sum(dtype='d')
    return 100*(even/odd-1)


def replay(api, tmp, path):
    decoder = Path("anti-gravity/scripts/sof3_decode.exe")
    raw, info = tmp/"frame.u16", tmp/"frame.json"
    subprocess.run([decoder, path, raw, info], check=True, stdout=subprocess.PIPE)
    m = json.loads(info.read_bytes())
    t = m['tags']
    w, h = m['width'], m['height']
    iso = m['exif']['ISOSpeedRatings'][0]
    assert t['33422'] == [2,1,1,0] and t['33421'] == [2,2]
    assert (w,h) == (4032,3024) and t['50714'][0] == 528 and t['50717'][0] == 4095
    src = np.fromfile(raw,dtype='uint16').reshape(h,w)
    assert src.max() <= 4095
    gains = 1/np.array(t['50728'])
    r, _, b = gains/gains.min()
    shot, var = t['51041'][2:4] or t['51041'][:2]
    limit = 2.5*min(.012,.00075*math.sqrt(max(1,iso/100)))
    z = min(1,max(0,math.log2(iso/400)))
    z = z*z*(3-2*z)
    mode = 4 if iso >= 2000 else 2
    cfa = np.empty((h,w),'f')
    api.reconstruct(src*4,cfa,w,h,r,b)
    rgb = np.empty((h,w,3),'f')
    api.process(cfa,rgb,w,h,3,z,var,shot,r,b,limit,mode)
    y = rgb @ np.array([.2289746,.6917385,.0792869],'d')
    g, l = parity(rgb[...,1]), parity(y)
    clip = (src.astype('f')-528)/3567 >= .83354
    print(f"{path.name} ISO {iso} m{mode} clip={clip.sum()} G={g:+.7f}% Y={l:+.7f}%", flush=True)
    alt = 6-mode
    api.process(cfa,rgb,w,h,3,z,var,shot,r,b,limit,alt)
    print(f"  alternate m{alt} G={parity(rgb[...,1]):+.7f}% Y={parity(rgb @ np.array([.2289746,.6917385,.0792869],'d')):+.7f}%",flush=True)
    return iso,g,l,int(clip.sum())


def run(extra=()):
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        api = compile_shaders(tmp)
        api.process.argtypes = api.reconstruct.argtypes[1:2]*2+[ct.c_int]*3+[ct.c_float]*6+[ct.c_int]
        try:
            rows = [replay(api,tmp,p) for p in archive+list(extra)]
        finally:
            if os.name == 'nt':
                import _ctypes
                _ctypes.FreeLibrary(api._handle)
        assert [r[0] for r in rows[:6]] == [100,125,2000,8000,32,125]
        assert [r[3] for r in rows[4:6]] == [3371967,850706]
        assert all(abs(e)<=.11 for _,g,y,_ in rows for e in (g,y)), rows
        for row,reference in zip(rows[2:4],[(-.0067480,-.0055264),(-.0000368,-.0000371)]):
            assert np.allclose(row[1:3],reference,rtol=0,atol=1e-6), row
        if extra:
            assert any(r[0] <= 125 and r[3] > 0 for r in rows[6:]) and max(r[0] for r in rows[6:]) >= 2000


if __name__ == '__main__':
    run(sys.argv[1:])
