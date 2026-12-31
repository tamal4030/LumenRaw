"""Windows/Linux numerical regression. Run from repository root with NumPy and Clang or ZIG."""
from pathlib import Path
import ctypes as ct
import json
import tempfile
import os
import numpy as np
from build13_host import compile_shaders, W, H

ptr = np.ctypeslib.ndpointer(dtype='f', flags='C_CONTIGUOUS')


def hp(v):
    v = v[8:-8,8:-8]
    return np.median(abs(v[1:-1,1:-1]-.25*(v[1:-1,:-2]+v[1:-1,2:]+v[2:,1:-1]+v[:-2,1:-1])))


def b12_wide(raw):
    # Interior, full-weight 5x5 estimator from bda49c7. This isolates
    # the binomial support before any confidence/edge or display mapping.
    y,x = np.ogrid[:H,:W]
    site = (2*(y%2)+x%2)^3
    def plane(mask):
        a = raw*mask
        for axis in (0,1):
            a = (np.roll(a,-2,axis)+4*np.roll(a,-1,axis)+6*a+
                 4*np.roll(a,1,axis)+np.roll(a,2,axis))/8
        return a
    g = .5*plane((site==1)|(site==2))
    return np.array([hp(plane(site==k)-g) for k in [0,3]])


def optics(api):
    api.process.argtypes = [ptr,ptr]+[ct.c_int]*3+[ct.c_float]*6+[ct.c_int]
    s,o,r,b = .000462403,1.04298e-6,2.164,2.109
    gains = np.array([[b,1],[1,r]],'f')
    raw = np.random.default_rng(1401).standard_normal((H,W),dtype='f')
    for y in range(2):
        for x in range(2):
            g = gains[y,x]
            raw[y::2,x::2] *= np.sqrt(g*g*o+g*s*.02)
    raw += .02
    ref = b12_wide(raw)
    lum = np.array([.2289746,.6917385,.0792869],'f')
    def develop(src, mode, red=3):
        out = np.empty((*src.shape,3),'f')
        api.process(src,out,src.shape[1],src.shape[0],red,1,o,s,r,b,.00663,mode)
        return out
    def scores(out):
        g = out[:,:,1]
        parity = 100*((g[::2,::2].mean()+g[1::2,1::2].mean())/
                      (g[::2,1::2].mean()+g[1::2,::2].mean())-1)
        return parity,np.array([hp(out[:,:,i]-g) for i in (0,2)])
    bias13,hp13 = scores(develop(raw,0))
    before = develop(raw,1)@lum
    out = develop(raw,2)
    bias14,hp14 = scores(out)
    err = abs(before-out@lum).max()
    print('12 MP parity %',bias13,'->',bias14,'HP B12 estimator, B13, B14',ref,hp13,hp14,
          'reduction',hp13/hp14,'max luminance delta',err)
    assert abs(bias14)<=.11 and err<1.e-6 and (hp14<ref).all() and (hp13/hp14>4).all()
    # Uniform magenta and an achromatic hard edge must survive both CFA orders.
    y,x = np.ogrid[:64,:64]
    for red in [0,3]:
        site = (2*(y%2)+x%2)^red
        src = np.where((site==0)|(site==3),.32,.15).astype('f')
        assert np.max(abs(develop(src,2,red)-[.32,.15,.32]))<1.e-6
        edge = np.where(x-y//2>16,.74,.01).astype('f')
        assert np.max(abs(develop(edge,2,red)[6:-6,6:-6]-edge[6:-6,6:-6,None]))<1.e-5
        src[:,32:] = np.array([r,1,1,b],'f')[site[:,32:]]
        old,new = [develop(src,m,red) for m in [1,2]]
        def magenta(rgb):
            return np.minimum(rgb[:,31,0],rgb[:,31,2])-rgb[:,31,1]
        assert np.max(abs(old@lum-new@lum))<1.e-6
        assert magenta(new).mean() < .5*magenta(old).mean()
    print('PASS two CFA phases, saturated fringe, genuine purple, slanted edge')


def gain(api):
    api.gainCodes.argtypes = [ptr,ptr,ptr,ct.c_int,ct.c_float]
    scene = np.empty((H,W,3),'f')
    base = np.ones((H,W),'f')
    codes = np.empty_like(base)
    for scale in (.5,1,2):
        scene[:H//2] = np.array([2,.25,.1])/scale
        scene[H//2:] = np.array([5,-.5,.1])/scale
        api.gainCodes(scene,base,codes,W*H,scale)
        assert np.all(np.rint(codes*65535)==1)
    for ev in [.149,.15,.151]:
        scene.fill(2**ev)
        base[:64] = .25
        base[64,0] = 0
        api.gainCodes(scene,base,codes,W*H,1)
        k = np.rint(codes*65535)
        possible = k.max()>=np.ceil(1+(2**.15-1)*65534/7)
        def group(a):
            return a.reshape(H//2,2,W//2,2)
        extra = group(base*(k-1)).sum((1,3))*(1.75/65534)
        extra[group(k).min((1,3))==0] = 0
        alt = group(base).mean((1,3))+extra
        assert alt.shape==(1512,2016) and np.isfinite(alt).all()
        assert not extra[:32].any() and extra[32,0]==0
        assert possible == (ev>=.15) and (np.log2(alt.max())>=.15)==possible
        print('12 MP altH model',ev,np.log2(alt.max()),'admission',possible)
    assert W*H*8/2**20==93.0234375


def tiles():
    # Compare full arrays of the exact tap indices and fractions on each
    # axis. Their Cartesian product covers every site of the 12 MP grid.
    for n,offset in [(W,0),(W,-.25),(H,-.25)]:
        p = np.arange(n,dtype='f')
        direct = p*.5+offset
        q = p%16*.5+offset+1
        assert np.array_equal(q%1,direct%1)
        for k in [0,1]:
            index = p//16*8-1+np.floor(q)+k
            assert np.array_equal(index.clip(0,n//2-1),(np.floor(direct)+k).clip(0,n//2-1))
            assert np.all(np.floor(q)+k<10)
    # Warp prediction affects cache placement only. Compare all taps at
    # 12 MP under a projective drift, row wobble and abrupt cache misses.
    misses = 0
    x = np.arange(W,dtype='f')[None,:]
    for top in range(0,H,144):
        y = np.arange(top,top+144,dtype='f')[:,None]
        def warp(x,y):
            return ((x+8*np.sin(.04*y)+y*.003)/(1+.000001*x),y+x*.001-1.75)
        qx,qy = warp(x,y)
        cx,cy = warp(x//16*16+7.5,y//16*16+7.5)
        ok = (qx>=0)&(qx<=W-1)&(qy>=0)&(qy<=H-1)
        for q,c,n in [(qx,cx,W),(qy,cy,H)]:
            q = .5*q-.25
            start = np.floor(.5*c-.25)-4
            index = np.floor(q)-start
            hit = ok&(index>=0)&(index<9)
            misses += (ok&~hit).sum()
            for k in [0,1]:
                direct = (np.floor(q)+k).clip(0,n//2-1)
                actual = (start+index+k).clip(0,n//2-1)
                assert np.all(actual[hit]==direct[hit])
    assert misses>0
    print('Warped cache misses by axis',misses)
    print('PASS 420f all 12 MP coordinates, UV reads/group for six frames',6*256*4,'->',6*100)


def transitions():
    def plan(n,elevated=False):
        result = []
        while n>0:
            count = min(n,(3 if n%2 else 2) if elevated else 4)
            if count>2 and n-count==1:
                count -= 1
            result.append(count)
            n -= count
        return result
    for frames in [3,5,9,15,30,60,120,300,600,0]:
        for elevated in [False,True]:
            groups = plan(frames,elevated) if frames else [2 if elevated else 4]*25
            assert min(groups)>=2 and max(groups)<=4 and (not frames or sum(groups)==frames)
            for stop in range(sum(groups)+1):
                # Failure or stop at any callback. A partial bracket's valid
                # prefix is integrated in FIFO order, then the stream joins.
                integrated = []
                delivered = 0
                for n in groups:
                    queue = list(range(delivered,min(delivered+n,stop)))
                    integrated.extend(queue)
                    delivered += len(queue)
                    if len(queue)!=n or delivered==stop:
                        break
                assert integrated==list(range(stop))
    assert plan(5)==[3,2] and plan(9)==[4,3,2]
    gate = dict(size=(W,H),code='420f',binned=False,lo=1,hi=30,exposure=1,photo=True,high=True)
    def choose(items,wide):
        valid = [a for a in items if a['size']==(W,H) and a['code']=='420f' and not a['binned']
                 and a['lo']<=1 and a['hi']>=30 and a['exposure']>=1 and a['photo']]
        return next((a for a in valid if wide and a['high']),valid[0] if valid else None)
    bad = [gate|{k:v} for k,v in dict(size=(1920,1080),code='420v',binned=True,lo=2,
                                     hi=29,exposure=.99,photo=False).items()]
    assert choose(bad,True) is None
    uw = gate|dict(high=False)
    for n in [0,1,54,88]:
        items = [uw]+(bad*13)[:n]+[gate]
        assert choose(items,True) is gate and choose(items,False) is uw
    report = Path('LumenRaw-Report.json')
    if report.exists():
        for camera in json.loads(report.read_text(encoding='utf8'))['cameras']:
            formats = []
            for f in camera['device']['formats']:
                photos = [(p['width'],p['height']) for p in f['supportedMaxPhotoDimensions']]
                size = f['videoDimensions']
                for fps in f['frameRates']:
                    formats.append(dict(size=(size['width'],size['height']),code=f['mediaSubType']['fourCC'],
                                        binned=f['isVideoBinned'],lo=fps['minFPS'],hi=fps['maxFPS'],
                                        exposure=f.get('maxExposureDurationSeconds',0),photo=(W,H) in photos,
                                        high=(2*W,2*H) in photos,index=f['index']))
            item = choose(formats,True)
            assert item and item['index']==54
            print('Recorded format match',item)
    engine = Path('Camera/CameraEngine.swift').read_text(encoding='utf8')
    assert 'formats[54]' not in engine and 'output.captureReadiness' in engine and 'try await consumer.value' in engine
    assert engine.index('logFailure(error,id: photo.') < engine.index('let pts = photo.timestamp') < engine.index('control.receivedPhoto()')
    print('PASS format discovery and Bulb prefix model through 600s, open, thermal and tail failures')


if __name__=='__main__':
    tiles()
    transitions()
    with tempfile.TemporaryDirectory() as folder:
        api = compile_shaders(Path(folder))
        try:
            gain(api)
            optics(api)
        finally:
            if os.name=='nt':
                import _ctypes
                _ctypes.FreeLibrary(api._handle)
