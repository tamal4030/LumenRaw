"""Strict Clang replay of the Wide DNG corpus. Optional extra paths are fresh originals."""
import base64
import struct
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


def wide_profile(m, iso, weight, match):
    # The paired suite capture logged this Robertson interpolation weight.
    # Reject a different calibration instead of silently using it on other shots.
    t = m['tags']
    assert t['50778'] == [17] and t['50779'] == [21] and not any(t[k] for k in ('50723','50724','50727','50964','50965'))
    neutral, mix = {620.3077: (.46550745,.74219817),
                    143.82812: (.40602695941027334,1.)}[iso]
    assert abs(t['50728'][0]-neutral)<1e-6
    cm = ((1-mix)*np.array(t['50721']) + mix*np.array(t['50722'])).reshape(3,3)
    xyz = np.linalg.solve(cm,np.diag(t['50728']))
    bradford = np.array([[.8951,.2664,-.1614],[-.7502,1.7135,.0367],[.0389,-.0685,1.0296]])
    ratio = (bradford @ [.950456,1,1.089058]) / (bradford @ xyz @ np.ones(3))
    adapt = np.linalg.solve(bradford,np.diag(ratio) @ bradford)
    p3 = np.array([[2.493497,-.931384,-.402711],[-.829489,1.762664,.023625],[.035846,-.076172,.956885]])
    transform = (p3 @ adapt @ xyz) * (2**t['50730'][0]/max(t['50728']))
    op = base64.b64decode(m['opcodeList3Base64'])
    assert struct.unpack_from('>II',op)==(1,3) and len(op)==76
    radial = struct.unpack_from('>7d',op,20)
    a = np.clip(math.log2(iso/200)/3,0,1)
    return np.array([*transform.ravel(),weight,*radial,1-.5*a*a*(3-2*a),match],'f')


def trace_paired(api, m, cfa, rgb, r, b, var, shot):
    h,w = cfa.shape
    # The pipeline used the live readings logged for the two paired stills.
    exif = m['exif']['ISOSpeedRatings'][0]
    iso = {640:620.3077,160:143.82812}[exif]
    z = min(1,max(0,math.log2(iso/400)))
    z = z*z*(3-2*z)
    limit = 2.5*.00075*math.sqrt(iso/100)
    ptr = np.ctypeslib.ndpointer(dtype=np.float32,flags='C_CONTIGUOUS')
    api.wideTrace.argtypes = [ptr,ptr,ct.c_int,ct.c_int,ptr,ct.c_float,ct.c_float,ct.c_uint]
    api.wideTrace.restype = None
    stages = np.empty((h,w,4),'f')
    center = np.s_[h//2-512:h//2+512,w//2-512:w//2+512]
    def crop(y,radius):
        return y[h//2-radius:h//2+radius,w//2-radius:w//2+radius]
    def symmetric(y):
        ratio = parity(y)
        return ratio/(1+ratio/200)
    def metrics(y):
        # Preserve historical 1024 and add the hardware audit's 1000 crop.
        return np.array([parity(y),parity(y[center]),symmetric(crop(y,500))])
    controls = [('B17',0.,0.),('m4',1.,0.)] if exif==640 else []
    for name,weight,match in controls+[('B19',float(exif==640),float(exif==640))]:
        profile = wide_profile(m,iso,weight,match)
        api.develop(cfa,rgb,w,h,3,z,var,shot,r,b,limit,2,profile)
        for look in ([1,2,3] if name=='B19' else [1]):
            api.wideTrace(rgb,stages,w,h,profile,shot,var,look)
            green, lens, linear, display, master = [metrics(a) for a in
                (rgb[...,1],stages[...,0],stages[...,1],stages[...,2],stages[...,3])]
            print('Wide whole/1024/1000 (%)',exif,name,'look',look,'G',green,'lens Y',lens,
                  'P3 Y',linear,'display Y',display,'master Y',master,flush=True)
            if name=='B19':
                assert max(abs(green[0]),abs(linear[0])) <= (.055 if exif==640 else .11)
                assert np.max(np.abs([display,master])) <= .11
                if exif==160:
                    assert np.max(np.abs([green,linear])) <= .11
                    for label,stage in [('display',2),('master',3)]:
                        center1k = crop(stages[...,stage],500)
                        tiles = np.array([[symmetric(center1k[y:y+200,x:x+200])
                                           for x in range(0,1000,200)] for y in range(0,1000,200)])
                        print('ISO 160',label,'25 tiles (%) min/max/center',
                              tiles.min(),tiles.max(),tiles[2,2],flush=True)
                        assert np.max(abs(tiles)) <= .11,(look,label,tiles)
                    tile = symmetric(crop(stages[...,2],100))
                    y = crop(stages[...,2],500)
                    a,b0,c,d = y[::2,::2],y[::2,1::2],y[1::2,::2],y[1::2,1::2]
                    mean,delta = (a+b0+c+d)*.25,(a+d-b0-c)*.5
                    bins = []
                    for lo,hi in [(.01,.05),(.05,.1),(.1,.2),(.2,.4)]:
                        ok = (mean>=lo)&(mean<hi)
                        assert ok.sum() > 100
                        bins.append(100*delta[ok].sum(dtype='d')/mean[ok].sum(dtype='d'))
                    print('ISO 160 center 200 / signed luma bins (%)',tile,np.array(bins),flush=True)
                    assert abs(tile) <= .11
                    assert max(map(abs,bins)) <= .11


def green_noise(tags):
    # NoiseProfile may describe all sites together or give a pair per color.
    noise = tags['51041']
    assert len(noise) in (2,6)
    return noise[2:4] if len(noise)==6 else noise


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
    shot, var = green_noise(t)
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
    historical = g,l
    clip = (src.astype('f')-528)/3567 >= .83354
    print(f"{path.name} ISO {iso} m{mode} clip={clip.sum()} G={g:+.7f}% Y={l:+.7f}%", flush=True)
    alt = 6-mode
    api.process(cfa,rgb,w,h,3,z,var,shot,r,b,limit,alt)
    print(f"  alternate m{alt} G={parity(rgb[...,1]):+.7f}% Y={parity(rgb @ np.array([.2289746,.6917385,.0792869],'d')):+.7f}%",flush=True)
    if iso in (160,640):
        trace_paired(api,m,cfa,rgb,r,b,var,shot)
    # Use the actual tile origin on every DNG. Keep the independent
    # pre-B18 m2/m4 goldens above to catch drift in the legacy reference.
    a = np.clip((iso-800)/800,0,1)
    b18 = min(1,1.5*z)*(1-a*a*(3-2*a))
    high = np.clip((iso-1600)/400,0,1)
    profile = np.zeros(19,'f')
    profile[[0,4,8]] = 1
    profile[9] = max(b18,high*high*(3-2*high))
    profile[18] = b18
    api.develop(cfa,rgb,w,h,3,z,var,shot,r,b,limit,2,profile)
    g = parity(rgb[...,1])
    l = parity(rgb @ np.array([.2289746,.6917385,.0792869],'d'))
    print(f"  B19 ISO {iso} G={g:+.7f}% Y={l:+.7f}%",flush=True)
    if iso == 640:
        assert max(abs(g),abs(l)) <= .055
    return iso,g,l,int(clip.sum()),historical


def run(extra=()):
    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        api = compile_shaders(tmp)
        api.process.argtypes = api.reconstruct.argtypes[1:2]*2+[ct.c_int]*3+[ct.c_float]*6+[ct.c_int]
        api.develop.argtypes = api.process.argtypes + api.process.argtypes[:1]
        api.develop.restype = api.process.restype = api.reconstruct.restype = None
        try:
            rows = [replay(api,tmp,p) for p in archive+list(extra)]
        finally:
            if os.name == 'nt':
                import _ctypes
                _ctypes.FreeLibrary(api._handle)
        assert [r[0] for r in rows[:6]] == [100,125,2000,8000,32,125]
        assert [r[3] for r in rows[4:6]] == [3371967,850706]
        assert all(abs(e)<=.11 for _,g,y,_,old in rows for e in (g,y,*old)), rows
        for row,reference in zip(rows[2:4],[(-.0067480,-.0055264),(-.0000368,-.0000371)]):
            assert np.allclose(row[4],reference,rtol=0,atol=1e-6), row
        if len(extra) >= 3:
            assert any(r[0] == 640 and r[3] == 0 for r in rows[6:])
            assert any(r[0] <= 125 and r[3] > 0 for r in rows[6:]) and max(r[0] for r in rows[6:]) >= 2000
        if len(extra) == 4:
            assert sorted(r[0] for r in rows[6:]) == [125,160,640,2500]
            assert len(set(p.resolve() for p in archive+list(extra))) == 10
        print(f'PASS {len(rows)} Wide DNGs')


if __name__ == '__main__':
    run([Path(a) for a in sys.argv[1:]])
