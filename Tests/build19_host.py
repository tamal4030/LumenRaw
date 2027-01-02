"""Run from the repo root with ZIG set. Pass a Probe 2 result JSON to replay its sweeps."""
import base64
import ctypes as ct
import json
import math
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

import numpy as np

import build12_clang as clang
from build13_host import compile_shaders, section
from build17_raw import green_noise, wide_profile

BASE = '0f6adc6ec6c80fdcf9f9884cfcb5a721bb38450a'
AUDITED = 'bbe336f791c70e0bc48d4c35b57073a7599df1ba'
EVIDENCE = Path('anti-gravity/build18/20270101T213916Z/pulled_originals/usb')
OFFSETS = np.arange(-100,101)/1000
CAMERA = np.array([[0,-1,0],[-1,0,0],[0,0,-1]],float)


def read(path):
    return Path(path).read_text(encoding='utf8')


def frozen(path,revision=BASE):
    return subprocess.check_output(['git','show',revision+':'+path]).decode('utf8')


def msl_keywords():
    # The host C++ shim accepts Metal qualifiers as identifiers. Look for
    # declarator punctuation, allowing real qualifiers like device float*.
    name = re.compile(r'\b(?:coherent|device|constant|thread|threadgroup|threadgroup_imageblock|'
                      r'object_data|ray_data|kernel|vertex|fragment|mesh|object|intersection|visible|stitchable)'
                      r'\b(?=\s*[=,;()\[{])')

    def collisions(source):
        # Preserve offsets for diagnostics while skipping comments, strings,
        # attributes and the MSL 3.2 coherent(device) qualifier.
        code = re.sub(r'//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\])*"|\[\[.*?\]\]|\bcoherent\s*\(\s*device\s*\)',
                      lambda m: ' '*len(m[0]),source,flags=re.S)
        return [(source.count('\n',0,m.start())+1,m[0]) for m in name.finditer(code)]

    assert collisions('float coherent=smoothstep(a,b,c);\nvoid f(float thread);') == [(1,'coherent'),(2,'thread')]
    assert not collisions('kernel void f(coherent(device) device float* p [[buffer(0)]]); // coherent;')
    for path in ('Metal/Demosaic.metal','Metal/LongExpShaders.metal'):
        hits = collisions(read(path))
        assert not hits, (path,hits)
    print('PASS Metal reserved names in demosaic and long exposure shaders')


def quarantine():
    for path in ('Camera','App','UI','Export','Motion','Processing','Diagnostics','Metal','Tools'):
        changed = subprocess.check_output(['git','diff','--name-only',BASE,'--',path]).decode().splitlines()
        allow = {'App/Info.plist','Diagnostics/ReadoutTrace.swift','Diagnostics/PhotonTransfer.swift',
                 'Metal/Demosaic.metal','Metal/LongExpShaders.metal','Metal/PipelineCache.swift',
                 'Processing/BayerCalibration.swift','Processing/LongExpBlender.swift',
                 'Processing/RawDeveloper.swift','Tools/usb_matrix.ps1'}
        assert set(changed)<=allow,changed
    for path in ('Metal/LongExpShaders.metal','Metal/PipelineCache.swift','Diagnostics/PhotonTransfer.swift'):
        assert read(path)==frozen(path,AUDITED)
    path = 'Tools/usb_matrix.ps1'
    assert read(path)==frozen(path).replace('$ready.build -ne 18','$ready.build -ne 19')
    path = 'Processing/LongExpBlender.swift'
    old,new = frozen(path),read(path)
    for start,end in [('    private func schedulePreview','    private func renderPreview'),
                      ('            let tail = batch.count-1','            // Serial dispatches'),
                      ('        let terminal = run.options.seconds','        count += observations.count'),
                      ('        case .lowLightBulb:\n            var p = LRBulbParams()', '    //')]:
        assert section(new,start,end)==section(old,start,end)
    assert '!opt.stress30' in new and '#if LR_GPU_DIAGNOSTICS' in new
    def release(source):
        return re.sub(r'(?ms)^#if LR_GPU_DIAGNOSTICS\n(.*?)^#endif\n',
                      lambda m: m[1].partition('#else\n')[2],source)
    assert release(new)==release(frozen(path,AUDITED))
    counter_masks(new)
    for token in ('!opt.comet && p.decayGamma == 1','p.estimator == 0','batch.allSatisfy',
                  'is10Bit == 0','isFullRange == 1','exposureScale == 1','cometDecay == 0',
                  'psos[fast] == nil ? name : fast','MTLSize(width: 16,height: 16'):
        assert token in new
    path = 'Metal/LongExpShaders.metal'
    old,new = frozen(path),read(path)
    for start,end in [('inline float median9','kernel void gyro_luma'),
                      ('inline uint registrationDrop','// Measure robust normal-flow')]:
        assert section(new,start,end)==section(old,start,end)
    assert '.sample(' not in new and new.count('interiorR32F(cur,q)')==2
    assert 'all(q>=1) && all(q<=level-2)' in new and 'any(q<1) || any(q>level-2)' in new
    assert 'y = y/255.0f;' in new and 'c = (c-128.0f)/255.0f;' in new
    assert section(new,'    float3 rgb = y +','    if (lrVideoFast || p.exposureScale') == section(
        old,'    float3 rgb = y +','    if (p.exposureScale')
    path = 'Diagnostics/ReadoutTrace.swift'
    old,new = frozen(path),read(path)
    for start,end in [('        let last = edges.last','        let fallback = ultra'),
                      ('    static let searchMS','    // '),('        let vertical = gravity.y','    static func persist'),
                      ('        let boundary =','        Self.persist')]:
        assert section(new,start,end)==section(old,start,end)
    assert 'let diff = v-(xb-xa)/(b.t-a.t)' in new and 'left.inverse.act(normal)' in new
    assert 'let normal = plumbNormal(p,at: p.t+center' in new and 'let slope = p.skew' not in new
    assert 'simd_cross(gravity,SIMD3<Double>(p.u,p.v,1))' in new
    assert section(old,'        let a = rates[index], b = rates[index+1]','        let gravity = LongMath') == section(
        new,'        let a = rates[index], b = rates[index+1]','        return LongMath')
    assert 'rates.count <= 1024' in new and 'edges.count <= 256' in new
    assert 'frames==0.0f && hi.get_width()==4032u && hi.get_height()==3024u' in read('Metal/Demosaic.metal')
    assert 'forDemosaic(wideStill: plan.lens == .wide && !plan.high)' in read('Processing/RawDeveloper.swift')
    assert 'flags.w |= 1 << 31' in read('Processing/BayerCalibration.swift')
    print('PASS production scope, frozen scheduling, readout gates, tracker, Bulb and recovery')


def counter_masks(source):
    # Model every possible fallback with last command's counters still in
    # the buffer. Read the bit positions and required masks from Swift.
    encoder = section(source,'    mutating func encoder','    func report')
    assert 'private var recorded: UInt8 = 0' in source and 'activeTimes = slot.timings' in source
    assert 'guard let encoder = command.makeComputeCommandEncoder(descriptor: pass) else { return nil }' in encoder
    assert encoder.index('guard let encoder') < encoder.index('recorded |= 1 << (start / 2)')
    assert 'activeTimes?.encoder(cmd,0) ?? cmd.makeComputeCommandEncoder()' in source
    assert 'activeTimes?.encoder(command,name == "resolve_snapshot" ? 4 : 2)' in source
    assert 'shared ?? timed ?? command.makeComputeCommandEncoder()' in source
    assert 'let recordedTimes = activeTimes' in source and 'recordedTimes?.report(command' in source
    assert source.index('guard recorded ==') < source.index('buffer.resolveCounterRange')
    masks = re.search(r'guard recorded == \(checkpoint \? (0b[01]+) : (0b[01]+)\) else \{ return \}',source)
    assert masks
    for stages,required in [(2,int(masks[2],2)),(3,int(masks[1],2))]:
        for failures in range(1<<stages):
            recorded = 0
            for start in range(0,2*stages,2):
                if not failures & (1 << (start//2)):
                    recorded |= 1 << (start//2)
            assert (recorded==required)==(failures==0)
    print('PASS 12 timestamp mask cases including reused slots and nil encoders')


def blend(tmp):
    # Exercise the actual state updates for both values of the function constant.
    # The existing host texture shim supplies linear samples to both versions.
    old = section(frozen('Metal/LongExpShaders.metal'),'inline float3 opticalSkirt','inline float median9')
    prev = 'namespace prior {\n'+clang.translate_blend(old)+'\n}\n'
    fast = 'namespace fast { constexpr bool lrVideoFast=true;\n'+clang.blend+'\n}\n'
    code = clang.source.replace(clang.blend,prev+fast+clang.blend)
    code = code.replace('for(uint mode=0;', 'for(uint size=1;size<=7;size++) for(uint mode=0;')
    code = code.replace('float4 fused[12]={}', 'float4 base[12]={},special[12]={},fused[12]={}')
    code = code.replace('float4 v[6]={};','if(size<=6) n=min(size,93-start);\n            float4 v[6]={};')
    code = code.replace('b.motionScale=1; b.readNoiseB=.000016f; b.huberK=1.345f;',
                        'b.motionScale=mode==1?2:1; b.readNoiseB=.000016f; b.huberK=mode==1?2:1.345f;')
    calls = section(code,'            video_trails_batch(','            for(int j=0;j<12;j++)')
    code = code.replace(calls,calls+calls.replace('video_', 'prior::video_').replace('fused','base')+
        calls.replace('video_', 'fast::video_').replace('fused','special')+"""
            assert(!__builtin_memcmp(fused,base,sizeof(base)));
            if(a.decayGamma==1) assert(!__builtin_memcmp(special,base,8*sizeof(float4)));
            if(!b.estimator) assert(!__builtin_memcmp(special+8,base+8,4*sizeof(float4)));
""")
    assert 'fast::video_smooth_batch' in code and 'size<=7' in code and 'mode==1?2:1' in code
    unit,exe = tmp/'fast.cpp',tmp/'fast.exe'
    unit.write_text(code,encoding='utf8')
    subprocess.run([os.environ['ZIG'],'c++','-I.','-std=c++17','-O2','-UNDEBUG','-fno-fast-math',
                    '-ffp-contract=off','-Wall','-Wextra','-Werror',str(unit),'-o',str(exe)],check=True)
    subprocess.run([exe],check=True)
    # Every interior IC-LK tap must equal its clamped counterpart at all levels.
    for stride in (2,4,8,16,32):
        dim = np.ceil(np.array([4032,3024])/stride).astype(int)
        q = np.random.default_rng(stride).uniform(1,dim-2,(20000,2)).astype('f')
        q[:2] = [1,1],dim-2
        at = np.floor(q).astype(int)
        for delta in ((0,0),(1,0),(0,1),(1,1)):
            assert np.array_equal(at+delta,np.clip(at+delta,0,dim-1))
    print('PASS B18 vs B19 generic, Permanent and Huber FP32 state, all tails, dropped warp, interior taps')


def optics_api(tmp,reference=False):
    if reference:
        api = compile_shaders(tmp,shader=frozen('Metal/Demosaic.metal'),harness=frozen('Tests/optics_host.cpp'))
    else:
        api = compile_shaders(tmp)
    ptr = api.reconstruct.argtypes[1]
    api.develop.argtypes = [ptr,ptr]+[ct.c_int]*3+[ct.c_float]*6+[ct.c_int,ptr]
    api.develop.restype = None
    if not reference:
        api.developForLens.argtypes = api.develop.argtypes+[ct.c_bool]
        api.developForLens.restype = None
    api.wideTrace.argtypes = [ptr,ptr,ct.c_int,ct.c_int,ptr,ct.c_float,ct.c_float,ct.c_uint]
    api.wideTrace.restype = None
    return api


def texture_chart(tmp,baseline,current):
    # Use the actual suite DNG's gains, shot/read noise, matrix and lens
    # calibration. The chart goes into the tile after white balancing.
    path = EVIDENCE/'20270102-032427-733/images/wide_raw.dng'
    info = tmp/'calibration.json'
    subprocess.run(['anti-gravity/scripts/sof3_decode.exe',path,tmp/'frame.u16',info],
                   check=True,stdout=subprocess.PIPE)
    m = json.loads(info.read_bytes())
    assert m['exif']['ISOSpeedRatings']==[160] and (m['width'],m['height'])==(4032,3024)
    iso = 143.82812
    profile = wide_profile(m,iso,0.,0.)
    gains = 1/np.array(m['tags']['50728'])
    r,_,b = gains/gains.min()
    shot,var = green_noise(m['tags'])
    floor = .001875*math.sqrt(iso/100)
    periods = (4,6,8,12)
    levels = ((.10,.03),(.20,.04),(.40,.08),(.70,.02))
    directions = ((1,0),(0,1),(.6,.8),(-.8,.6))
    chart = np.empty((3024,4032),'f')
    y,x = np.mgrid[:189,:1008]
    for j,(dx,dy) in enumerate(directions):
        for k,(level,amplitude) in enumerate(levels):
            for l,period in enumerate(periods):
                row = (4*k+l)*189
                chart[row:row+189,j*1008:(j+1)*1008] = level+amplitude*np.cos(
                    2*np.pi*(dx*x+dy*y)/period+np.pi/8)

    def modulation(shader,source):
        h,w = chart.shape
        rgb,stages = np.empty((h,w,3),'f'),np.empty((h,w,4),'f')
        shader.develop(source,rgb,w,h,3,0.,var,shot,r,b,floor,2,profile)
        shader.wideTrace(rgb,stages,w,h,profile,shot,var,1)
        assert np.isfinite(rgb).all() and np.isfinite(stages).all()
        result = np.empty((4,4,4,4))
        for row in range(16):
            for col in range(4):
                # Exclude chart transitions. Project onto the input fundamental
                # so added noise or harmonics cannot count as retained detail.
                roi = np.s_[row*189+16:row*189+173,col*1008+24:col*1008+984]
                wave = chart[roi].astype('d')
                wave -= wave.mean()
                wave /= (wave*wave).sum()
                planes = (rgb[...,1],stages[...,1],stages[...,2],stages[...,3])
                result[row//4,row%4,col] = [(plane[roi]*wave).sum() for plane in planes]
        return result

    # Add the DNG green noise model to the neutral chart. Give the two
    # kernels identical samples and always measure against the clean wave.
    noisy = chart.copy()
    rng = np.random.default_rng(651)
    for row in noisy:
        row += rng.normal(size=len(row))*np.sqrt(var+shot*row)
    for label,source in [('clean',chart),('noise',noisy)]:
        ref = modulation(baseline,source)
        assert np.all(ref>0)
        retained = modulation(current,source)/ref
        worst = retained.min(axis=(0,2))
        print('Calibrated 4032x3024',label,'vs B18, worst G/P3/display/master per period',
              worst, 'master by level and period',retained[...,3].min(axis=2),
              'maximum deviation',abs(retained-1).max(),flush=True)
        assert np.all(worst>=np.array([.90,.95,.95,.95])[:,None]),worst
        assert np.array_equal(retained[3],np.ones_like(retained[3]))
    print('PASS texture chart, horizontal, vertical and two oblique directions')


def unchanged_optics(baseline,current):
    # An RGGB active area 4034x3026 cropped to 4032x3024 shifts both
    # axes by one, yielding the same red index as the normal Wide gate.
    rng = np.random.default_rng(4512)
    raw = rng.uniform(-.005,.96,(96,96)).astype('f')
    reference = np.empty((*raw.shape,3),'f')
    actual = np.empty_like(reference)
    for iso in (32,100,125,143.82812,160,400,640,800,2000,2500,8000):
        floor = .001875*math.sqrt(max(1,iso/100))
        z = np.clip(math.log2(iso/400),0,1)
        z = z*z*(3-2*z)
        for wide,red in ((True,3),(False,0),(False,1),(False,2),(False,3)):
            profile = np.zeros(19,'f')
            profile[[0,4,8]] = 1
            if wide:
                profile[18] = min(1,1.5*z) if iso<1600 else 0
                profile[9] = max(profile[18],float(iso>=2000))
            args = (96,96,red,z,6.59562e-7,.000271659,1.,1.,floor,2,profile)
            baseline.develop(raw,reference,*args)
            current.developForLens(raw,actual,*args,wide)
            assert np.isfinite(actual).all()
            same = np.array_equal(actual.view('u4'),reference.view('u4'))
            assert same == (not wide or iso not in (143.82812,160)),(iso,wide,red)
    print('PASS bitwise B18 optics outside phase band and Ultra Wide at all four crop parities')


def soft_edges(baseline,current):
    # A two-level test alone misses the response of a partially resolved
    # slanted edge. Compare gradient energy on the same interior as the audit.
    y,x = np.mgrid[:96,:96]
    profile = np.zeros(19,'f')
    profile[[0,4,8]] = 1
    def slope(api,raw):
        rgb = np.empty((*raw.shape,3),'f')
        api.develop(raw,rgb,96,96,3,0.,6.59562e-7,.000271659,1.,1.,.001875*math.sqrt(1.4382812),2,profile)
        return np.linalg.norm(np.diff(rgb[12:-12,12:-12,1],axis=1))
    ratios = []
    for width in (.4,.65,.9,1.2,2.):
        raw = (.2+.1*np.tanh((x-47.85-(y-48)*.25)/width)).astype('f')
        ratios.append(slope(current,raw)/slope(baseline,raw))
    assert np.all(np.abs(np.array(ratios)-1)<.01),ratios
    print('PASS softened slanted edges, minimum gradient norm vs B18',min(ratios))


def optics(tmp):
    api = optics_api(tmp)
    y,x = np.mgrid[:96,:96]
    profile = np.zeros(19,'f')
    profile[[0,4,8]] = 1
    def process(raw,iso,red=3):
        rgb = np.empty((96,96,3),'f')
        floor = .001875*math.sqrt(max(1,iso/100))
        api.develop(raw.astype('f'),rgb,96,96,red,0.,6.59562e-7,.000271659,1,1,floor,2,profile)
        return rgb[6:-6,6:-6]
    try:
        worst = 0.
        for iso in (125,130,143.82812,160,180,200):
            for slope in (0,.25,.5,1,2,-.5):
                for shift in (47,48):
                    for white in (.37,.70,.83354):
                        raw = np.where(x >= slope*(y-48)+shift,white,.01)
                        err = np.max(abs(process(raw,iso)-raw[6:-6,6:-6,None]))
                        worst = max(worst,err)
        assert worst<=1e-6,worst
        ramp = .02+.001*x+.002*y
        assert np.max(abs(process(ramp,160)[...,1]-ramp[6:-6,6:-6]))<1e-6
        print('PASS 216 neutral and clipped slanted steps, max error',worst)
        old = tmp/'baseline'
        old.mkdir()
        prior = optics_api(old,reference=True)
        try:
            unchanged_optics(prior,api)
            soft_edges(prior,api)
            texture_chart(tmp,prior,api)
        finally:
            if os.name=='nt':
                import _ctypes
                _ctypes.FreeLibrary(prior._handle)
    finally:
        if os.name=='nt':
            import _ctypes
            _ctypes.FreeLibrary(api._handle)


def video_transfer(tmp):
    # Invoke the production matrix, transfer, gamut and exposure code. The
    # separate perimeter test covers taps and both chroma-siting conventions.
    shader = 'Metal/LongExpShaders.metal'
    marker = '// All warps are inverse gathers'
    old = section(frozen(shader),'inline float3 videoP3',marker)
    live = section(read(shader),'inline float3 videoP3',marker)
    code = '#include <cassert>\n#include <cstring>\n#include "Docs/Codex/SharedABI/LumenRawABI.h"\n'
    code += read('Tests/optics_host.cpp').split('// INSERT')[0]
    code += 'float3 exp(float3 v){return {std::exp(v.x),std::exp(v.y),std::exp(v.z)};}\n'
    code += 'float3 abs(float3 v){return {std::abs(v.x),std::abs(v.y),std::abs(v.z)};}\n'
    code += 'namespace previous {\n'+old+'}\n'
    code += 'namespace generic {constexpr bool lrVideoFast=false;\n'+live+'}\n'
    code += 'namespace common {constexpr bool lrVideoFast=true;\n'+live+'}\n'
    code += """
int main() {
    int checks=0;
    for (uint format=0;format<4;++format) for (uint m=0;m<3;++m)
    for (uint transfer=1;transfer<4;++transfer) for (uint gamut=0;gamut<3;++gamut)
    for (float exposure:{1.f,.8125f}) {
        LRLinearizeParams p={};
        p.is10Bit=format>>1; p.isFullRange=format&1; p.exposureScale=exposure;
        p.transferID=transfer; p.gamutID=gamut; p.ycbcrMatrixID=m; p.hlgWhiteScale=3.774f;
        for(uint i=0;i<1024;i++) {
            float scale=p.is10Bit ? 1.f : .25f;
            float y=float(i)*scale;
            float2 uv={float((i*17+71)%1024)*scale,float((i*71+503)%1024)*scale};
            float3 ref=previous::videoP3(y,uv,p);
            float3 g=generic::videoP3(y,uv,p);
            assert(!std::memcmp(&ref,&g,3*sizeof(float)));
            if(format==1 && exposure==1.f) {
                float3 f=common::videoP3(y,uv,p);
                assert(!std::memcmp(&ref,&f,3*sizeof(float)));
                checks++;
            }
        }
    }
    assert(checks==27648);
}
"""
    unit,exe = tmp/'video.cpp',tmp/'video.exe'
    unit.write_text(code,encoding='utf8')
    subprocess.run([os.environ['ZIG'],'c++','-I.','-std=c++17','-O2','-UNDEBUG','-fno-fast-math',
                    '-ffp-contract=off','-Wall','-Wextra','-Werror',str(unit),'-o',str(exe)],check=True)
    subprocess.run([exe],check=True)
    print('PASS bitwise videoP3 transfer, matrix and gamut, 221184 generic and 27648 specialized vectors')


def archived():
    def probe(prefix):
        path, = list(EVIDENCE.glob('*gate3_probe*/'+prefix+'*/1.json'))
        return json.loads(path.read_bytes())['probes']
    for row,pairs,bad,rms in zip(probe('1D3218E1'),(200,163),(1,0),(135.894,107.895),strict=True):
        assert row['reason']=='ambiguous clock offset' and 'sweepF64LE' not in row
        assert int(row['pairs'])==pairs and int(row['rowFail'])==bad and float(row['rowCorrelation'])>.8
        err,ratio = map(float,(row['gyroResidualPxPer30HzFrame'],row['gyroErrorRatio']))
        assert err>3 and ratio>.25 and abs(err/math.sqrt(ratio)-rms)<.01
    row, = probe('9AC7101D')
    assert float(row['MAD'])==0 and int(row['n'])==2530 and float(row['cutoff'])*3567==.25
    assert int(row['low'])+int(row['high'])==1566 and row['A.measuredSeconds']==row['B.measuredSeconds']
    # Synthetic distribution with the archived counts. The old JSON does
    # not contain the rejected pixels or the individual gyro measurements.
    means = np.repeat([0.,-1.,1.],[2530,758,808])/3567
    assert (abs(means)<=float(row['cutoff'])).sum()==2530
    assert (abs(means)<=2/3567).sum()==4096
    assert 'max(2.0/3567.0,3*spread)' in read('Diagnostics/PhotonTransfer.swift')
    for n in (3500,3501,4096):
        signal = means.copy()
        signal[n:] = 3.5/3567
        signal[2500:2502] = np.array([-2,2])/3567
        delta = np.tile([-1.,1.],2048)/3567
        delta[0] = 10/3567
        limit = max(2/3567,3*np.sort(abs(signal))[2048])
        mask = abs(signal)<=limit
        assert mask.sum()==n and (mask.sum()>3500)==(n>3500) and abs(signal[mask].mean())<.015
        assert np.isfinite(np.var(delta[mask])) and np.var(delta[mask])>np.var(np.clip(delta[mask],-limit,limit))
    print('PASS both B18 negative fixtures, zero MAD, quantized and hot samples, variance and count boundaries')


def unpack(payload):
    data = np.frombuffer(base64.b64decode(payload,validate=True),dtype='<f8')
    version,shutter,n,m,k = data[:5]
    assert version==1 and shutter>0 and 0<n<=256 and 1<m<=1024 and k==201
    i = 5+int(n)*11
    j = i+int(m)*7
    assert len(data)==j+402
    return shutter,data[5:i].reshape(-1,11),data[i:j].reshape(-1,7),data[j:].reshape(-1,2)


def rotate(v,omega):
    # Rodrigues in double precision, independent of the Swift quaternions.
    angle = np.linalg.norm(omega,axis=-1,keepdims=True)
    axis = omega/np.where(angle>0,angle,1.)
    return (v*np.cos(angle)+np.cross(axis,v)*np.sin(angle)+
            axis*np.sum(axis*v,axis=-1,keepdims=True)*(1-np.cos(angle)))


def sweep(shutter,edges,rates,*,legacy_skew=False):
    a,p,b = edges[:-2],edges[1:-1],edges[2:]
    dt = b[:,0]-a[:,0]
    v = (b[:,1]-a[:,1])/dt
    t = rates[:,0]
    assert np.all(np.diff(t)>0) and np.all(np.diff(edges[:,0])>0)
    keep = ((a[:,8]==b[:,8]) & (dt<.1) & (abs(v)>80) & (abs(v)<6000) & (abs(p[:,2])<180) &
            (a[:,0]-.1>=t[0]) & (b[:,0]+.1+shutter<=t[-1]) &
            (abs(a[:,1]+v*(p[:,0]-a[:,0])-p[:,1])<20))
    a,p,b,v,dt = (x[keep] for x in (a,p,b,v,dt))
    assert len(p)>=20 and min(sum(v>0),sum(v<0))>=6
    # Parallelize over clock hypotheses and edges. Traverse the left
    # interval backwards so the inverse applies segments in reverse order.
    center = OFFSETS[:,None]+.5*shutter
    mid = p[:,0]+center
    u = (p[:,1]-p[:,5])/p[:,3]
    y = (.5*p[:,7]-p[:,6])/p[:,4]
    gravity = np.stack([np.interp(mid,t,rates[:,i]) for i in (4,5,6)],axis=-1) @ CAMERA.T
    # Independent plane construction. The gravity direction and the center
    # ray both lie in the plumb line's plane at this clock hypothesis.
    normal = np.cross(gravity,np.stack([u,y,np.ones_like(u)],axis=-1))
    assert np.all(np.isfinite(normal))
    if legacy_skew:
        slope = p[:,2]/p[:,7]*p[:,4]/p[:,3]
        normal = np.stack([np.ones_like(u),-slope,slope*y-u],axis=-1)
    def endpoint(end,sign):
        ray = np.broadcast_to(normal,mid.shape+(3,)).copy()
        start = mid
        stop = end[:,0]+center
        while True:
            active = sign*(stop-start)>0
            if not active.any():
                break
            i = np.searchsorted(t,start,side='right' if sign>0 else 'left')-1
            assert np.all((i>=0)&(i+1<len(t)))
            span = t[i+1]-t[i]
            if np.any(active & (span>.035)):
                raise ValueError('gyro gap')
            nxt = np.minimum(t[i+1],stop) if sign>0 else np.maximum(t[i],stop)
            f = ((start+nxt)*.5-t[i])/span
            rate = rates[i,1:4]+(rates[i+1,1:4]-rates[i,1:4])*f[...,None]
            ray = rotate(ray,(rate @ CAMERA.T)*(start-nxt)[...,None])
            start = nxt
        assert np.all(abs(ray[...,0])>1e-9)
        height = (.5*end[:,7]-end[:,6])/end[:,4]
        return end[:,5]-end[:,3]*(ray[...,1]*height+ray[...,2])/ray[...,0]
    predicted = (endpoint(b,1)-endpoint(a,-1))/dt
    costs = np.sum((predicted-v)**2,axis=1)
    j = np.argmin(costs)
    offset = OFFSETS[j]
    # The landscape gate applies only to the best clock, as in the app.
    gravity = gravity[j]
    vertical = gravity[:,1]-y*gravity[:,2]
    assert np.all(abs(vertical)>.6)
    corrected = p[:,2]-p[:,7]*p[:,3]/p[:,4]*(gravity[:,0]-u*gravity[:,2])/vertical
    readout = np.dot(v-v.mean(),corrected-corrected.mean())/np.sum((v-v.mean())**2)
    corr = np.corrcoef(v,corrected)[0,1]
    error = math.sqrt(costs[j]/len(v))/30
    unique = not np.any((abs(OFFSETS-offset)>=.010)&(costs<=costs[j]*1.01+1e-8))
    passed = (len(edges)>=24 and len(t)>100 and abs(offset)<.1 and unique and .001<=readout<=.032
              and corr>.8 and error<=3 and costs[j]/np.sum(v*v)<.25)
    return passed,offset,readout,error,corr,costs


def synthetic():
    t = np.arange(210)/30
    stamps = np.arange(-30,731)/100
    peak = 0.
    for focal,delay,readout in [(2980.,-.027,.007906),(1485.,-.040,.008695)]:
        for sign in (-1,1):
            # Exact projected yaw with a small measured principal point shift.
            # The two endpoints have different intrinsics.
            cx = 2016+6*np.cos(6*t)
            fx = focal*(1+.01*np.sin(4*t))
            def x(at):
                angle = sign*(.19*np.sin(6*at)+.055*np.sin(10*at))
                return 2016+6*np.cos(6*at)+focal*(1+.01*np.sin(4*at))*np.tan(angle)
            speed = (x(t+1/30)-x(t-1/30))*15
            edges = np.zeros((len(t),11))
            edges[:,0],edges[:,1],edges[:,2],edges[:,3] = t,x(t),2+readout*speed,fx
            edges[:,4],edges[:,5],edges[:,6:8] = focal,cx,[1512,3024]
            edges[:,9:] = [1,1]
            rates = np.zeros((len(stamps),7))
            times = stamps-delay-.002
            rates[:,0],rates[:,4] = stamps,sign
            rates[:,1] = sign*(1.14*np.cos(6*times)+.55*np.cos(10*times))
            passed,offset,fit,err,corr,costs = sweep(.004,edges,rates)
            assert passed and offset==delay and abs(fit-readout)<1e-9 and corr>.99999,(offset,fit,err,corr)
            peak = max(peak,err)
            payload = np.r_[1,.004,len(t),len(stamps),201,edges.ravel(),rates.ravel(),
                            np.stack([OFFSETS,costs],axis=1).ravel()].astype('<f8')
            recovered = unpack(base64.b64encode(payload.tobytes()))
            for a,b in zip(recovered[1:],(edges,rates,payload[-402:].reshape(-1,2)),strict=True):
                assert np.array_equal(a,b)
            if sign>0:
                # A different pose before the first exposure may occur in
                # the search margin. Only the winning clock must be level.
                margin = rates.copy()
                margin[times<0,4:7] = [.5,-math.sqrt(.75),0.]
                assert sweep(.004,edges,margin)[:2]==(True,delay)
                for factor in (-1.,180/math.pi):
                    bad = rates.copy()
                    bad[:,1] *= factor
                    assert not sweep(.004,edges,bad)[0]
                bad = edges.copy()
                bad[:,3:5] *= .5
                assert not sweep(.004,bad,rates)[0]
                try:
                    sweep(.004,edges,np.delete(rates,np.s_[310:330],axis=0))
                except ValueError as exc:
                    assert str(exc)=='gyro gap'
                else:
                    raise AssertionError('accepted incomplete common support')
    # A repetition every 80 ms produces several equally good clocks within
    # the search window. Good edge correlation cannot rescue this sweep.
    freq = 2*math.pi/.08
    def periodic(at):
        return 2016+focal*np.tan(10/focal*np.sin(freq*at))
    edges[:,5] = 2016
    edges[:,3] = focal
    edges[:,1] = periodic(t)
    edges[:,2] = 2+readout*15*(periodic(t+1/30)-periodic(t-1/30))
    rates[:,1] = 10/focal*freq*np.cos(freq*(stamps-.002))
    passed,_,_,_,corr,costs = sweep(.004,edges,rates)
    close = OFFSETS[costs<=costs.min()*1.01+1e-8]
    assert not passed and corr>.8 and np.ptp(close)>=.079
    # Pure pitch, roll and yaw, then a noncommuting rotation and its inverse.
    normal = np.array([1.,-.03,-.2])
    for axis in np.eye(3):
        ray = rotate(normal,-CAMERA@axis*.21)
        assert np.allclose(rotate(ray,CAMERA@axis*.21),normal,rtol=0,atol=1e-14)
    a,b = np.array([.09,.06,0]),np.array([0.,.1,-.04])
    assert not np.allclose(rotate(rotate(normal,a),b),rotate(rotate(normal,b),a))
    assert np.allclose(rotate(rotate(rotate(rotate(normal,a),b),-b),-a),normal)
    print('PASS replay schema, bidirectional finite rotation, both lenses, synthetic max px/f',peak)


def coupled_sweeps():
    # Integrate a piecewise linear angular speed about a fixed oblique axis
    # analytically. Intersect the line at each row's own exposure time.
    times = np.arange(210)/30
    stamps = np.arange(-30,731)/100
    delay,shutter,readout = -.040,.004,.00870
    at = stamps-delay-.5*shutter
    speed = np.cos(2*np.pi*3.1*at)
    area = np.r_[0.,np.cumsum(np.diff(at)*(speed[1:]+speed[:-1])*.5)]
    def integral(t):
        k = np.searchsorted(at,t)-1
        return area[k]+(t-at[k])*(speed[k]+np.interp(t,at,speed))*.5
    for f,span in [(1485.,1/6),(2980.,3/8)]:
        for sign in (-1.,1.):
            axis = sign*np.array([-8000.,5400.,0.])/f
            def line(row):
                angle = integral(times+row*readout)-integral(0.)
                n = rotate(np.array([1.,0.,0.]),angle[:,None]*axis)
                return 2016-(f*n[:,2]+3024*row*n[:,1])/n[:,0]
            x,top,bottom = line(0),line(-span),line(span)
            assert max(abs(top+bottom-2*x))<20 and max(abs(top-x).max(),abs(bottom-x).max())<150
            edges = np.zeros((len(times),11))
            edges[:,0],edges[:,1],edges[:,2] = times,x,(bottom-top)/(2*span)
            edges[:,3:8],edges[:,9:] = [f,f,2016,1512,3024],[1,1]
            g = rotate(np.array([0.,sign,0.]),(area-integral(0.))[:,None]*axis)
            rates = np.c_[stamps,(-speed[:,None]*axis)@CAMERA,(g@CAMERA).astype('f')]
            old = sweep(shutter,edges,rates,legacy_skew=True)
            passed,offset,fit,err,corr,_ = sweep(shutter,edges,rates)
            if f==1485:
                assert not old[0] and abs(old[3]-3.683)<.001
            assert passed and offset==delay and err<=.5 and corr>.8,(offset,fit,err,corr)
            assert (fit,corr)==(old[2],old[4])  # readout regression unchanged
            print('PASS pitch+yaw focal/sign',f,sign,'old/new px/f',old[3],err,
                  'offset, readout, correlation',offset,fit,corr)


LENSES = {'1× Wide','0.5× Ultra Wide'}


def probe_rows(result):
    rows = result.get('probes')
    if (result.get('errors') or not isinstance(rows,list) or len(rows)!=2 or
            any(not isinstance(r,dict) for r in rows) or {r.get('lens') for r in rows}!=LENSES):
        raise ValueError('Expected one Wide and one Ultra Wide sweep without USB errors')
    return rows


def completeness():
    wide,ultra = [{'lens':name} for name in sorted(LENSES,reverse=True)]
    for rows in ([],[wide],[ultra],[wide,wide],[ultra,ultra],[wide,{}],[wide,ultra,wide],
                 [wide,{'lens':'unknown'}],[wide,ultra]):
        try:
            probe_rows({'probes':rows,'errors':['incomplete'] if rows==[wide,ultra] else []})
        except ValueError:
            continue
        raise AssertionError(rows)
    assert probe_rows({'probes':[ultra,wide]})==[ultra,wide]
    print('PASS two-lens replay completeness and USB error rejection')


def replay(path):
    for row in probe_rows(json.loads(path.read_bytes())):
        shutter,edges,rates,recorded = unpack(row['sweepF64LE'])
        result = sweep(shutter,edges,rates)
        assert np.allclose(recorded[:,0],OFFSETS,atol=1e-12)
        assert np.allclose(recorded[:,1],result[-1],rtol=1e-7,atol=1e-6)
        print(row['lens'],'projected fit, offset, readout, px/f, correlation',*result[:-1])
        assert result[0] and row['continuousPreview']=='true' and row['dropped']==row['outOfBuffers']=='0'


if __name__ == '__main__':
    msl_keywords()
    quarantine()
    archived()
    synthetic()
    coupled_sweeps()
    completeness()
    with tempfile.TemporaryDirectory() as directory:
        blend(Path(directory))
        video_transfer(Path(directory))
        optics(Path(directory))
    for arg in sys.argv[1:]:
        replay(Path(arg))
    print('PASS Build 19 host gate. Physical A16 measurements remain separate.')
