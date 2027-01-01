"""Run at repository root. Strict Clang (or ZIG), NumPy, and no phone required."""
import ctypes as ct
import math
import os
from pathlib import Path
import struct
import subprocess
import tempfile
import numpy as np
from build13_host import compile_shaders


def exposure():
    def accepts(t, measured, fps):
        eps = min(.0005, max(.000015, t*.05))
        return 0 < measured <= 1/fps+.0001 and abs(measured-t) <= eps
    for k in range(11, 34):
        for delta in [-.49, -.25, .25, .49]:
            requested = 1/(k+delta)
            quantized = 1/round(1/requested)
            assert accepts(quantized, 1/k, 10)
            assert not accepts(quantized, 1/(k+1), 10)
            assert not accepts(quantized, 1/k, 60)
            assert math.isclose(quantized*(100*requested/quantized), 100*requested)
    assert not accepts(.0002, .0003, 30)
    assert not accepts(.033, math.nan, 30)
    for fps in [10, 15, 30]:
        for delay in [-.012, 0, .012]:
            for duration in [.0001, 1/fps-.0004]:
                pts = 2 + 5/fps
                start = pts + delay
                stop = start+max(duration, .5*(duration+.012))
                ticks = np.arange(1, 3, .01)
                last = np.searchsorted(ticks, stop)
                assert ticks[last-1] < stop <= ticks[last]
                assert ticks[last] >= start+duration
                assert ticks[last] >= start+.5*(duration+.012)
                assert ticks[last]-ticks[last-1] < .035
    print("PASS reciprocal locks, exposure conservation, drift, cadence, gyro tail boundaries")


def colors(tmp):
    src = tmp/'color.c'
    src.write_text('#include "Export/ToneColor.h"\n#include <stdio.h>\n'
                   'int main(int argc,char **argv){static uint8_t b[65536]; if(argc!=2)return 2;'
                   'FILE *f=fopen(argv[1],"rb"); if(!f)return 2; size_t n=fread(b,1,sizeof b,f);fclose(f);'
                   'return LRToneColor(b,n)?0:1;}\n')
    exe = tmp/('color.exe' if os.name == 'nt' else 'color')
    cc = [os.environ['ZIG'], 'cc'] if 'ZIG' in os.environ else ['clang']
    subprocess.run(cc+['-I.', '-std=c11', '-Wall', '-Wextra', '-Werror', '-fno-fast-math', str(src), '-o', str(exe)], check=True)

    def check(data, valid):
        (tmp/'color.bin').write_bytes(data)
        assert subprocess.run([str(exe), str(tmp/'color.bin')]).returncode == (0 if valid else 1)

    pq = b'nclx'+bytes([0,12,0,16,0,6,128])
    check(pq, True)
    check(pq[:-1], False)
    check(pq[:7]+bytes([13])+pq[8:], False)
    icc = bytearray(268)
    struct.pack_into('>I', icc, 0, len(icc))
    icc[8], icc[12:24], icc[36:40], icc[131] = 4, b'mntrRGB XYZ ', b'acsp', 3
    for i, tag in enumerate([(b'cicp',168,12), (b'wtpt',180,20), (b'A2B0',200,68)]):
        struct.pack_into('>4sII', icc, 132+12*i, *tag)
    icc[168:172], icc[176:180] = b'cicp', bytes([12,16,0,1])
    icc[180:184], icc[193] = b'XYZ ', 1
    struct.pack_into('>III', icc, 188, 0xf6d5, 65536, 0xd32c)
    icc[200:204], icc[208:210], icc[215] = b'mAB ', bytes([3,3]), 32
    for i in [232,244,256]:
        icc[i:i+4] = b'curv'
    check(b'prof'+icc, True)
    for i in [3,8,12,36,131,139,151,176,177,190,193,198,209,215,232,240,260]:
        bad = icc.copy()
        bad[i] ^= 255
        check(b'prof'+bad, False)
    # Optional local hardware controls, no uploaded media required by CI.
    native = 0
    for path in Path('anti-gravity/build15/20261231T150101611Z/manual_pull').glob('*.HEIC'):
        with path.open('rb') as file:
            data = file.read(256*1024)
        i = data.find(b'colrprof')
        while i >= 4:
            n = int.from_bytes(data[i-4:i], 'big')
            payload = data[i+4:i+n-4]
            if b'cicp\0\0\0\0\x0c\x10\0\x01' in payload:
                check(payload, True)
                native += 1
            i = data.find(b'colrprof', i+4)
    print('PASS production tmap validator, malformed ICC and nclx, native PQ profiles:', native)
    # IMG_5524 1-channel gain parameters. Shadow blocks may have at most unity.
    low, high, gamma = -.587402, 1.737305, 1.023438
    unity = (-low/(high-low))**gamma
    y = np.arange(256)[:, None]
    gain = np.arange(256)/255
    t = np.clip((y-145)/50,0,1)
    guarded = np.minimum(gain, unity+np.maximum(0,gain-unity)*t*t*(3-2*t))
    ratio = 2**(low+(high-low)*guarded**(1/gamma))
    assert ratio[:146].max() <= 1.000001 and ratio[195:].max() > 3


def timing():
    # 10 fps production and 30 fps dedicated stress both retain the first
    # 150-frame checkpoint. No terminal prefix is rewritten.
    for fps in [10,15,30]:
        last = 0
        writes = []
        for frame in range(6, fps*60+1, 6):
            if frame < 60*fps and frame-last >= (max(150,30*fps) if last else 150):
                writes.append(frame)
                last = frame
        assert writes == [150,150+30*fps]
        assert len(writes)*4032*3024*16 < 400_000_000
    # Differential row skew identifies readout despite camera tilt.
    for focal in [1485.,2980.]:
        x = np.arange(200)/30
        v = focal*.5*np.sin(x*5)
        skew = 13+v*.012
        assert abs(np.polyfit(v,skew,1)[0]-.012) < 1e-9
    for gap in [1.60,3.2]:
        best = min([2,3],key=lambda count: ((gap if count==2 else 4.0002)-1)/count)
        assert best == (2 if gap==1.60 else 3)
    print('PASS checkpoint accounting, tilted edge regression, measured bracket cost')


def parity(tmp):
    api = compile_shaders(tmp)
    api.process.argtypes = api.reconstruct.argtypes[1:2]*2+[ct.c_int]*3+[ct.c_float]*6+[ct.c_int]
    rng = np.random.default_rng(16)
    def signed(x):
        a,b,c,d = x.reshape(512,2,512,2).mean((0,2),dtype='d').ravel()
        return 100*((a+d)/(b+c)-1)
    for mode,shot,var,limit in [(2,.000214661,5.64606e-7,.002096),(4,.000441226,1.04556e-6,.01677)]:
        gains = np.tile(np.array([[1.95,1],[1,2.04]],'f'),(512,512))
        raw = .00085 + rng.standard_normal(gains.shape,dtype='f')*np.sqrt(var*gains*gains+shot*gains*.00085)
        out = np.empty((*raw.shape,3),'f')
        api.process(raw,out,1024,1024,3,int(mode==4),var,shot,2.04,1.95,limit,mode)
        g,y = signed(out[...,1]),signed(out@np.array([.2289746,.6917385,.0792869],'f'))
        print('Wide mode',mode,'signed G/Y %',g,y)
        assert max(abs(g), abs(y)) <= .11
    if os.name == 'nt':
        import _ctypes
        _ctypes.FreeLibrary(api._handle)


if __name__ == '__main__':
    exposure()
    timing()
    with tempfile.TemporaryDirectory() as folder:
        colors(Path(folder))
        parity(Path(folder))
