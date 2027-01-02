"""Run from the repo root with NumPy and clang++ (or set ZIG to zig.exe)."""
import base64
import ctypes as ct
import os
from pathlib import Path
import re
import struct
import subprocess
import tempfile
import numpy as np

header = Path('Metal/BayerPipeline.h').read_text()
shader = Path('Metal/Demosaic.metal').read_text()
lens = "AAAAAgAAAA4BAwAAAAAAAAAAALAAAAABP/BZROAAAAAAAAAAAAAAAL/S8NEIH5LjAAAAAAAAAAA/71Z4xCOBZQAAAAAAAAAAv/LaSiIZmeYAAAAAAAAAAD/pYYnmAciLAAAAAAAAAAC/qhgIE/sv+QAAAAAAAAAAv8+Z+CdtNBsAAAAAAAAAAD+4FRINjQTTAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAP/AAAAAAAAA/4AAAAAAAAD/gAAAAAAAAAAAAAQAAAAMBAwAAAAAAAAAAADhAC3+tYAAAAL//KDdgAAAAQCKXjSAAAADAM49i4AAAAEArP7mAAAAAP9/rz+uCcvY/4BMl17VGDg=="
wide = 'AAAAAQAAAAMBAwAAAAAAAAAAADhAB+tI4AAAAMAPGcTgAAAAQCxlteAAAADAM5+7AAAAAEAimwMgAAAAP9/PaxdEIhU/4BrjoxG4RQ=='
uw = struct.unpack('>6I21d5I7d', base64.b64decode(lens))
assert uw[:2] == (2,14) and uw[27:29] == (1,3)
wide_k = struct.unpack('>5I7d',base64.b64decode(wide))[5:10]


def section(s, start, end):
    return s[s.index(start):s.index(end,s.index(start))]


def compile_shaders(tmp, *, shader=shader, harness=None):
    code = section(header,'struct OpticalParams','inline float supported')
    code += section(header,'inline float opposed','inline float2 relative')
    code += section(header,'constant float3x3 AGX_P3_IN','inline float3 encodeP3')+'}\n'
    code += section(shader,'inline float codeAtSite','kernel void prepareBayer')
    code += section(shader,'inline float lowPass','kernel void demosaicBayer')
    old = section(shader,'inline float greenAt','// On Wide the bias')
    old = old.replace('max(1.0f-stationary,smoothstep(3.0f*sigma,5.0f*sigma,span))','1.0f-stationary')
    code += old.replace('greenAt','legacyGreenAt').replace('min(1.0f,1.5f*iso)','iso').replace(
        '7.0f*sigma,14.0f*sigma,max(0.5f*same,span)','3.0f*sigma,6.0f*sigma,max(same,span)')
    if harness is None:
        harness = Path('Tests/optics_host.cpp').read_text()
    cpp = harness.replace('// INSERT',code)
    rgb = section(shader,'    float G=green[i];','    out=cleanChroma(')
    rgb = rgb.replace('float flat=', 'float flat=mode==0 ? 0.0f : ')
    cpp = cpp.replace('// RGB',re.sub('    float eps=.*','',rgb))
    src = tmp/'check.cpp'
    src.write_text(cpp)
    dll = tmp/('proof.dll' if os.name=='nt' else 'proof.so')
    cc = [os.environ['ZIG'],'c++'] if 'ZIG' in os.environ else ['clang++']
    subprocess.run(cc+['-O2','-std=c++17','-Wall','-Wextra','-Werror','-fno-fast-math',
                       '-ffp-contract=off','-shared','-fPIC',str(src),'-o',str(dll)],check=True)
    api = ct.CDLL(str(dll))
    ptr = np.ctypeslib.ndpointer(dtype=np.float32,flags='C_CONTIGUOUS')
    api.curve.argtypes = [ptr,ptr,ct.c_int,ct.c_uint]
    api.optics.argtypes = [ptr,ptr,ct.c_float,ct.c_float]
    api.mosaic.argtypes = [ptr,ptr,ct.c_int,ct.c_int,ct.c_uint,ct.c_float,ct.c_float]
    api.reconstruct.argtypes = [np.ctypeslib.ndpointer(dtype=np.uint16,flags='C_CONTIGUOUS'),ptr,
                                 ct.c_int,ct.c_int,ct.c_float,ct.c_float]
    api.opposedMean.argtypes = [ct.c_float,ct.c_float]
    api.opposedMean.restype = ct.c_float
    return api


W,H = 4032,3024


def test_mosaic(api):
    y,x = np.ogrid[:H,:W]
    # Repeating 64-pixel slanted neutral steps with cropped edge tests.
    edge = ((x-y//2) % 64) < 32
    src = np.where(edge,.7,.01).astype('f')
    out = np.empty((H,W,3),'f')
    worst, minimum = 0,1
    for iso in (0,.5,1):
        api.mosaic(src,out,W,H,3,iso,1.e-6)
        worst = max(worst,np.max(abs(out[6:-6,6:-6]-src[6:-6,6:-6,None])))
        for red in (0,3):
            for slope in [0,.25,.5,1,2,-.5]:
                m = np.where(x[:,:64]>=slope*(y[:64]-32)+32,.7,.01).astype('f')
                buf = np.empty((64,64,3),'f')
                api.mosaic(m,buf,64,64,red,iso,1.e-6)
                worst = max(worst,np.max(abs(buf[6:-6,6:-6]-m[6:-6,6:-6,None])))
            i = (x[:,:64]%2+2*(y[:64]%2))^red
            for boundary in (31,32):
                m = np.where(x[:,:64]<boundary,.01,np.where(i==0,.7,.08)).astype('f')
                api.mosaic(m,buf,64,64,red,iso,1e-6)
                minimum = min(minimum,buf[6:-6,boundary,0].min())
                assert abs(buf[6:-6,boundary,1:]-.08).max() < 1.e-5
    assert minimum>.699 and worst<1.e-6
    print('12 MP neutral max error',worst,'red seam minimum',minimum)
    rng = np.random.default_rng(13)
    noisy = (.18+.025*rng.standard_normal(src.shape,dtype='f')).astype('f')
    errors = []
    for iso in (0,1):
        api.mosaic(noisy,out,W,H,3,iso,.025**2)
        errors.append(np.mean((out[::2,::2,1]-.18)**2)**.5)
    print('flat patch green RMSE RCD / DLMMSE',errors,20*np.log10(errors[0]/errors[1]),'dB')
    assert errors[1] < .9*errors[0]
    # Flat WB-balanced G-only clips, actual 14-bit packed observations.
    # Half the scene is a saturated green with unequal, reliable R/B.
    cfa = x%2+2*(y%2)
    raw = np.where(x<W//2,np.choose(cfa,[.74,.55,.55,.35]),
                   np.choose(cfa,[.48,.85,.85,.60]))
    words = np.rint((528+3567*raw)*4).astype(np.uint16)
    api.reconstruct(words,src,W,H,2,1.8)
    api.mosaic(src,out,W,H,3,0,1e-6)
    before = np.array([.70,.55,1.332])
    after = out[:,10:W//2-20].mean(axis=(0,1),dtype='d')
    assert np.max(abs(after-before)) < .0002
    rgb = out[:,W//2+20:-10].mean(axis=(0,1),dtype='d')
    estimate = np.mean(np.cbrt([1.2,.864]))**3
    assert abs(estimate-rgb[1]) < .0002 and np.ptp(rgb)>.33
    print('12 MP unclipped chroma retained %.5f, one-channel recovery' % (np.ptp(after)/np.ptp(before)),rgb)


def test_color(api):
    def tone(samples,look=1):
        out = np.empty((len(samples),6),'f')
        api.curve(np.ascontiguousarray(samples,dtype='f'),out,len(samples),look)
        return out
    grey = np.array([0,.001,.01,.18,1,16.4])
    for look in [1,2,3]:
        v = tone(np.repeat(grey[:,None],3,axis=1),look)[:,0]
        encoded = np.where(v<.0031308,12.92*v,1.055*v**(1/2.4)-.055)
        assert np.all(np.diff(encoded)>0) and abs(encoded[3]-[.5024,.4878,.4892][look-1])<.0002
        if look==1: assert abs(encoded[1]-.0019)<.0001
        print('AgX',look,encoded)
    # Rec.2020-composed inset should admit every P3 primary.
    matrix = []
    for tag in ('IN','OUT'):
        block = section(header,'AGX_P3_'+tag,';')
        matrix.append(np.array(re.findall(r'(-?\d+\.\d+)f',block),float).reshape(3,3).T)
    assert abs(matrix[0]@matrix[1]-np.eye(3)).max()<1.e-6 and matrix[0].min()>0
    scale = np.linspace(0,1,8192)
    v = tone(np.repeat(np.exp2(scale*16.5-12.47393)[:,None],3,axis=1))[:,0]
    assert np.diff(v).min()>-1.e-5 and np.diff(v).max()<.0006
    primary = tone(np.eye(3)*.18)[:,:3]
    assert (primary.argmax(axis=1)==np.arange(3)).all() and np.ptp(primary,axis=1).min()>.12
    # Mode 4 of the host adapter supplies measured Wide S,O to Natural.
    toe = tone(np.repeat(grey[:,None],3,axis=1),4)[:,0]
    assert 0 == toe[0] < toe[1] < tone([[.001]*3])[0,0]
    assert abs(toe[3]-tone([[.18]*3])[0,0]) < 1.e-6
    rng = np.random.default_rng(13)
    for start in range(0,H,144):
        rgb = rng.standard_normal((W*min(144,H-start),3),dtype='f')*.003
        rgb[:,0] += .012
        rgb[::2,2] -= .008
        rgb[::100] = [np.inf,-np.inf,np.nan]
        rgb[1::100] = [64,16,3]
        pair = tone(rgb,4)
        assert np.isfinite(pair).all() and pair.min()>=0
        assert np.all(pair[:,3:]<=8*pair[:,:3]+1e-6)
        dark = pair[:,:3].max(axis=1)<.25
        assert np.array_equal(pair[dark,3:],pair[dark,:3])
    print('12 MP Wide S,O, red shadows, NaN/inf, gain <=8, dark gain exactly one')


def test_lens(api):
    result = np.zeros(6,'f')
    assert abs(sum(wide_k)+1-3.9798)<.0001
    for k in [wide_k,uw[32:37]]:
        data = np.asarray(uw[6:21]+k,'f')
        for iso in [35,200,400,800,1600,7840]:
            t = np.clip(np.log2(iso/200)/3,0,1)
            alpha = 1-.5*t*t*(3-2*t)
            api.optics(data,result,1,alpha)
            assert abs(result[1]-(1+alpha*sum(k)))<1e-5
            assert abs((result[0]-1)*2520+262.41)<.02
        print('lens corner EV',np.log2(1+sum(k)),'high ISO gain',result[1])
    api.optics(data,result,.5,1)
    assert abs((result[0]-1)*1260-8.12)<.02
    w = np.empty((1025,4),'f')
    for i in range(1025):
        api.optics(data,result,i/1024,1)
        w[i] = result[2:]
    assert np.max(abs(w.sum(axis=1)-1))<1.e-6
    # Full 12 MP pull grid, sharp checkerboard, separable cubic taps.
    overshoot = 0
    for start in range(0,H,144):
        y,x = np.ogrid[start:start+144,:W]
        r = np.hypot(x+.5-W/2,y+.5-H/2)/2520
        f = np.polynomial.polynomial.polyval(r,uw[6:21])
        u,v = (x+.5-W/2)/f+W/2-.5,(y+.5-H/2)/f+H/2-.5
        a,b = np.floor(u).astype(int),np.floor(v).astype(int)
        wx,wy = w[np.rint((u-a)*1024).astype(int)],w[np.rint((v-b)*1024).astype(int)]
        z,lo,hi = 0,1,0
        for i in range(4):
            for j in range(4):
                q = ((a+i-1)//16+(b+j-1)//16)%2
                z += q*wx[:,:,i]*wy[:,:,j]
                if i in (1,2) and j in (1,2):
                    lo,hi = np.minimum(lo,q),np.maximum(hi,q)
        overshoot = max(overshoot,z.max()-1,-z.min())
        z = np.clip(z,lo,hi)
        assert z.min()>=0 and z.max()<=1
    assert overshoot > .05
    print('12 MP pull, checkerboard overshoot',overshoot,'-> 0')


def cct():
    import ast
    table = np.array(ast.literal_eval(section(Path('Processing/BayerCalibration.swift').read_text(),
                    'let locus:', 'var last =').split(' = ')[1].strip()))
    def project(xyz):
        x,y,z = xyz
        u,v = np.array([4*x,6*y])/(x+15*y+3*z)
        m,a,b,t = table.T
        d = (v-b-t*(u-a))/np.hypot(t,1)
        j = np.where(d<=0)[0][0]
        return m[j-1]+(m[j]-m[j-1])*d[j-1]/(d[j-1]-d[j])
    assert abs(1e6/project([.950456,1,1.089058])-6504)<10
    a = np.array([1.215471,-.548420,-.222511,-.428164,1.463387,.02997,-.032034,.155100,.673413]).reshape(3,3)
    b = np.array([.876057,-.294514,-.118676,-.415294,1.281445,.108059,-.099689,.225580,.490279]).reshape(3,3)
    m = 1e6/5003
    for _ in range(30):
        w = np.clip((m-1e6/2856)/(1e6/6504-1e6/2856),0,1)
        m = project(np.linalg.solve(a*(1-w)+b*w,[.485999048,1,.547959864]))
    # Independent zero crossing by bisection instead of fixed point.
    left,right = 2856.,6504.
    for _ in range(50):
        t = (left+right)/2
        k = (1/t-1/2856)/(1/6504-1/2856)
        neutral = [.485999048,1,.547959864]
        solved = 1e6/project(np.linalg.inv((1-k)*a+k*b)@neutral)
        if solved > t: left=t
        else: right=t
    assert abs(t-1e6/m)<.001 and abs(t-4532.07)<.1
    print('UW Robertson CCT',1e6/m,'weight',w)


def schedule():
    # Bounds, not runtime predictions. Replay a three-second rearm vs
    # the observed smoke overhead, including 100 ms of work per photo.
    for overhead in [3,.3]:
        for total in [3,5,9,15,30,60,120,300,600]:
            sensor,stack,done = 0,0,0
            while done<total:
                batch = min(4,total-done)
                sensor += batch+overhead
                stack = max(stack,sensor)+.1*batch
                done += batch
            assert done==total and stack<total*4
            if total==60: print('Historical B13 model, 60 frames at rearm',overhead,'elapsed',stack,'duty',60/stack)
    assert 311118000+W*H*54+4224*3024*18+288*2**20 < 1450*2**20
    assert (W*H*16)//(W*H*3//2)+3-1-2 >= 9


def bindings():
    sources = shader + Path('Metal/LongExpShaders.metal').read_text() + Path('Metal/Viewfinder.metal').read_text()
    for name,textures,buffers in [
            ('prepareBayer',2,1), ('demosaicBayer',3,2), ('developBayer',2,2),
            ('resolveBayer',1,2), ('long_master',0,4), ('viewPixel',2,3)]:
        declaration = section(sources,name+'(', '{')
        for resource,count in [('texture',textures), ('buffer',buffers)]:
            actual = re.findall(resource+r'\((\d+)\)',declaration)
            assert sorted(map(int,actual)) == list(range(count)), (name,resource,actual)
    for file,required in {
        'Processing/RawDeveloper.swift': ['[raw,mosaic]', '[mosaic,mosaic,camera]',
            'setBytes(&frames,length:4,index:1)', 'setTexture(camera,index:0)',
            'setTexture(result,index:1)', 'setBuffer(samples,offset:0,index:1)',
            'setBytes(&constants,length:MemoryLayout<Calibration>.stride,index:0)'],
        'Processing/LongExpBlender.swift': ['"prepareBayer",[sensor,frame]){setUniform(c,$0,0)',
            '"demosaicBayer",[states[0],states[1],cameraRGB]', 'setUniform(Float(frames??count),e,1)',
            '"resolveBayer",[cameraRGB]', 'setBuffer(snapshot,offset:0,index:0)setUniform(calibration,e,1)'],
        'Export/PhotoExporter.swift': ['setBuffer(image.buffer,offset:0,index:0)', 'setBuffer(out,offset:0,index:1)',
            'setBytes(&region,length:16,index:2)', 'setBytes(&style,length:16,index:3)'],
        'Metal/Preview.swift': ['setFragmentTexture(luma,index:0)', 'setFragmentTexture(chroma,index:1)',
            'setFragmentBytes(&options,length:16,index:0)', 'setFragmentBytes(&viewport,length:16,index:1)',
            'setFragmentBuffer(clipBuffer??counters[0],offset:0,index:2)']
    }.items():
        swift = ''.join(Path(file).read_text(encoding='utf8').split())
        for pattern in required:
            assert pattern in swift, (file,pattern)
    tile = section(shader,'kernel void demosaicBayer','kernel void developBayer')
    size = sum(int(n)*4 for line in tile.splitlines() if 'threadgroup float ' in line
               for n in re.findall(r'\[(\d+)\]',line))
    size += sum(int(n)*8 for line in tile.splitlines() if 'threadgroup float2 ' in line
                for n in re.findall(r'\[(\d+)\]',line))
    assert size == 8736 and size <= 32768
    print('Metal slots, Swift bindings, demosaic threadgroup bytes',size)


def trial(api):
    bindings()
    test_mosaic(api)
    test_color(api)
    test_lens(api)
    cct()
    schedule()


if __name__=='__main__':
    with tempfile.TemporaryDirectory() as folder:
        api = compile_shaders(Path(folder))
        try:
            trial(api)
        finally:
            if os.name == 'nt':
                import _ctypes
                _ctypes.FreeLibrary(api._handle)
