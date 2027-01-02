"""Run from the repo root with ZIG set. Pass a Probe 2 result JSON to replay its sweeps."""
import base64
import ctypes as ct
import json
import math
import os
from pathlib import Path
import subprocess
import sys
import tempfile

import numpy as np

import build12_clang as clang
from build13_host import compile_shaders, section

BASE = '0f6adc6ec6c80fdcf9f9884cfcb5a721bb38450a'
EVIDENCE = Path('anti-gravity/build18/20270101T213916Z/pulled_originals/usb')
OFFSETS = np.arange(-100,101)/1000
CAMERA = np.array([[0,-1,0],[-1,0,0],[0,0,-1]],float)


def read(path):
    return Path(path).read_text(encoding='utf8')


def frozen(path):
    return subprocess.check_output(['git','show',BASE+':'+path]).decode('utf8')


def quarantine():
    for path in ('Camera','App','UI','Export','Motion','Processing','Diagnostics','Metal','Tools'):
        changed = subprocess.check_output(['git','diff','--name-only',BASE,'--',path]).decode().splitlines()
        allow = {'App/Info.plist','Diagnostics/ReadoutTrace.swift','Diagnostics/PhotonTransfer.swift',
                 'Metal/Demosaic.metal','Metal/LongExpShaders.metal','Metal/PipelineCache.swift',
                 'Processing/BayerCalibration.swift','Processing/LongExpBlender.swift','Tools/usb_matrix.ps1'}
        assert set(changed)<=allow,changed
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
                      ('    static let searchMS','    // '),('    private func verticalSkew','    static func persist'),
                      ('        let boundary =','        Self.persist')]:
        assert section(new,start,end)==section(old,start,end)
    assert 'let diff = v-(xb-xa)/(b.t-a.t)' in new and 'left.inverse.act(normal)' in new
    assert 'rates.count <= 1024' in new and 'edges.count <= 256' in new
    assert 'frames==0.0f && hi.get_width()==4032u && hi.get_height()==3024u' in read('Metal/Demosaic.metal')
    print('PASS production scope, frozen scheduling, readout gates, tracker, Bulb and recovery')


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


def optics(tmp):
    api = compile_shaders(tmp)
    ptr = api.reconstruct.argtypes[1]
    api.develop.argtypes = [ptr,ptr]+[ct.c_int]*3+[ct.c_float]*6+[ct.c_int,ptr]
    api.develop.restype = None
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


def sweep(shutter,edges,rates):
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
    mid = p[:,0]+OFFSETS[:,None]+.5*shutter
    slope = p[:,2]/p[:,7]*p[:,4]/p[:,3]
    u = (p[:,1]-p[:,5])/p[:,3]
    y = (.5*p[:,7]-p[:,6])/p[:,4]
    normal = np.stack([np.ones_like(u),-slope,slope*y-u],axis=-1)
    def endpoint(end,sign):
        ray = np.broadcast_to(normal,mid.shape+(3,)).copy()
        start = mid
        stop = end[:,0]+OFFSETS[:,None]+.5*shutter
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
    gravity = np.stack([np.interp(mid[j],t,rates[:,i]) for i in (4,5,6)],axis=1) @ CAMERA.T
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


def replay(path):
    for row in json.loads(path.read_bytes())['probes']:
        shutter,edges,rates,recorded = unpack(row['sweepF64LE'])
        result = sweep(shutter,edges,rates)
        assert np.allclose(recorded[:,0],OFFSETS,atol=1e-12)
        assert np.allclose(recorded[:,1],result[-1],rtol=1e-7,atol=1e-6)
        print(row['lens'],'projected fit, offset, readout, px/f, correlation',*result[:-1])
        assert result[0] and row['continuousPreview']=='true' and row['dropped']==row['outOfBuffers']=='0'


if __name__ == '__main__':
    quarantine()
    archived()
    synthetic()
    with tempfile.TemporaryDirectory() as directory:
        blend(Path(directory))
        video_transfer(Path(directory))
        optics(Path(directory))
    for arg in sys.argv[1:]:
        replay(Path(arg))
    print('PASS Build 19 host gate. Physical A16 measurements remain separate.')
