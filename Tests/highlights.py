"""Phase 2.2 numerical references. Uses only the Python standard library."""
from math import cos, log2, pi, sqrt
from pathlib import Path
from random import Random
from struct import pack, unpack

LUMA = (0.2289746, 0.6917385, 0.0792869)
CCM = ((1.3, -0.25, -0.05), (-0.1, 1.15, -0.05), (0, -0.2, 1.2))
LENSES = [(3, 0.78353, 0.83354, (2.04, 1, 1.95)),
          (0, 0.82453, 0.87716, (2.087, 1, 1.838))]


def f32(x):
    return unpack('<f', pack('<f', x))[0]


def dot(a, b):
    return sum(i*j for i, j in zip(a, b))


def smooth(a, b, x):
    t = max(0, min(1, (x-a)/(b-a)))
    return t*t*(3-2*t)


def shoulder(y, knee):
    if y <= knee:
        return y
    if y >= 2.20:
        return 1.0
    x = y-knee
    room = 1-knee
    return knee+room*x/(room+(1-room/(2.20-knee))*x)


def natural(y, toe=0.001875):
    if y <= 0.65:
        return y*(0.64+0.36*smooth(0, min(0.015, max(0.010, 4*toe)), y) +
                  0.32*smooth(0.015, 0.06, y)*(1-smooth(0.28, 0.65, y)))
    return shoulder(y, 0.65)


def recover(rgb, measurement, safe, clip):
    y = dot(rgb, LUMA)
    keep = (1-0.99*smooth(0.76*safe, 0.99*safe, measurement))*(1-smooth(safe, clip, measurement))
    keep *= (1-smooth(0.54, 0.91, y))*(1-smooth(0.82, 1.32, max(rgb)))
    result = [y+(v-y)*keep for v in rgb]
    assert abs(dot(result, LUMA)-y) < 1e-10
    return result


def display(rgb, bulb=False):
    y = dot(rgb, LUMA)
    if y <= 0:
        return [0.0]*3
    mapped = (y if y <= 0.65 else 1-0.1225/(y-0.30)) if bulb else natural(y)
    if mapped >= 1:
        return [1.0]*3
    sat = (max(rgb)-min(rgb))/max(max(rgb), 1e-7)
    vibrance = 1 if bulb else 1+0.22*max(0, 1-sat)
    keep = smooth(0, 0.015, y)*(1-smooth(0.56, 0.93, y))
    chroma = [(v-y)*keep*vibrance*mapped/y for v in rgb]
    extent = max(max(chroma)/(1-mapped), -min(chroma)/mapped)
    scale = (1-0.04/(extent-0.6))/extent if extent > 0.8 else 1
    result = [mapped+scale*v for v in chroma]
    assert min(result) >= -1e-8 and max(result) <= 1.00000001
    return result


def channel(x, y, red):
    return (0, 1, 1, 2)[((x & 1)+2*(y & 1)) ^ red]


def demosaic(raw, x, y, red, gains):
    def tap(i, j):
        return f32(raw(x+i, y+j)*gains[channel(x+i, y+j, red)])
    c = tap(0, 0)
    l, r, u, d = tap(-1, 0), tap(1, 0), tap(0, -1), tap(0, 1)
    ll, rr, uu, dd = tap(-2, 0), tap(2, 0), tap(0, -2), tap(0, 2)
    diagonal = sum(tap(i, j) for i in [-1, 1] for j in [-1, 1])
    site = ((x & 1)+2*(y & 1)) ^ red
    if site in (1, 2):
        h = (5*c + 4*(l+r) - ll-rr - diagonal + (uu+dd)/2)/8
        v = (5*c + 4*(u+d) - uu-dd - diagonal + (ll+rr)/2)/8
        rgb = (h, c, v) if site == 1 else (v, c, h)
    else:
        g = (4*c+2*(l+r+u+d)-ll-rr-uu-dd)/8
        other = (6*c+2*diagonal-1.5*(ll+rr+uu+dd))/8
        rgb = (c, g, other) if site == 0 else (other, g, c)
    grad = max(abs(ll-rr), abs(uu-dd))
    diff = min(max(abs(l-c), abs(r-c)), max(abs(u-c), abs(d-c)))
    nw, se, ne, sw = tap(-1, -1), tap(1, 1), tap(1, -1), tap(-1, 1)
    lo, hi = min(c, ll, rr, uu, dd), max(c, ll, rr, uu, dd)
    step = max(min(abs(t-lo), abs(t-hi)) for t in (c, l, r, u, d, nw, se, ne, sw))
    strength = smooth(0.025, 0.12, grad)*(1-smooth(0.015, 0.075, min(diff, step)/max(grad, 0.001)))
    ve = max(abs(u-c), abs(d-c), abs(l-nw), abs(r-se), abs(r-ne), abs(l-sw))
    he = max(abs(l-c), abs(r-c), abs(u-nw), abs(d-se), abs(u-ne), abs(d-sw))
    contrast = max(abs(v-c) for v in (l, r, u, d))
    line = smooth(0.0005, 0.002, contrast)*(1-smooth(0.04, 0.16, min(ve, he)/max(contrast, 0.001)))
    strength = max(line, strength)
    return [f32(v+(c-v)*strength) for v in rgb]


def develop(raw, x, y, lens, measured, bulb=False):
    red, safe, clip, wb = lens
    rgb = demosaic(raw, x, y, red, wb)
    n = 3 if bulb else 1
    p3 = [n*v for v in recover([f32(dot(row, rgb))/n for row in CCM], measured, safe, clip)]
    return p3, display(p3 if bulb else [v/clip for v in p3], bulb)


def check_highlights():
    worst = 1
    for lens in LENSES:
        red, safe, clip, _ = lens
        for patch in [(0.62, clip, 0.72), (0.36, 0.64, safe-0.002), (safe, 0.53, 0.35),
                      (clip,)*3, (0.34, safe, 0.47), (0.4, 0.5, clip), (clip, 0.5, 0.4)]:
            for n in (1, 3):
                def raw(x, y):
                    return f32(n*patch[channel(x, y, red)])
                for x in range(2):
                    for y in range(2):
                        for rgb in develop(raw, x, y, lens, max(patch), n == 3):
                            ratio = max(rgb)/max(min(rgb), 1e-4)
                            assert min(rgb) > 0.35 and ratio <= 1.05, (lens, patch, n, rgb)
                            worst = max(worst, ratio)
        # A blue-only transient is invisible to a three-frame average.
        levels = (0.001, clip, 0.001)
        assert sum(levels)/3 < safe
        rgb = recover((0.12, 0.23, 1.16), max(levels), safe, clip)
        assert max(rgb) == min(rgb)
        for p3 in [(8.4846, 3.8159, 9.9712), (9.8075, 4.739, 11.5217), (1.0528, 1.0528, 1.70)]:
            rgb = display(recover(p3, 0, safe, clip), True)
            assert max(rgb) == min(rgb)
    print(f'PASS both CFA orders and 3-frame Bulb, worst linear/display highlight ratio {worst:.6f}')


def check_detail():
    # Impulse response isolates the four MHC kernels, including the
    # negative far taps. A bilinear or center-only path must fail.
    for site, expected in [(0, (1, 0.5, 0.75)), (1, (0.625, 1, 0.625)),
                           (2, (0.625, 1, 0.625)), (3, (0.75, 0.5, 1))]:
        response = demosaic(lambda x, y: float(x == y == 0), 0, 0, site, (1, 1, 1))
        assert tuple(response) == expected
    for red, _, _, wb in LENSES:
        for dx, dy in [(1, 0), (0, 1), (1, 1), (1, -1), (2, 1), (1, -2)]:
            def coord(x, y):
                return dx*x+dy*y
            for phase in (0, 1):
                def edge(x, y):
                    return (0.01 if coord(x, y) < phase else 0.72)/wb[channel(x, y, red)]
                for x in range(-5, 6):
                    for y in range(-5, 6):
                        rgb = demosaic(edge, x, y, red, wb)
                        expected = 0.01 if coord(x, y) < phase else 0.72
                        assert max(abs(c-expected) for c in rgb) < 1e-6, (x, y, rgb)
            if dx and dy:
                continue
            # Test fine neutral lines at low contrast. Measure 1/8 cycle
            # per pixel and compare the missing-green error with bilinear.
            def signal(x, y):
                return 0.2+0.01*cos(2*pi*coord(x, y)/8)
            def bars(x, y):
                return signal(x, y)/wb[channel(x, y, red)]
            err = bilinear = fringe = 0
            for x in range(16):
                for y in range(16):
                    rgb = demosaic(bars, x, y, red, wb)
                    truth = signal(x, y)
                    fringe = max(fringe, max(rgb)-min(rgb))
                    if channel(x, y, red) != 1:
                        estimate = sum(signal(x+i, y+j) for i, j in ((1,0),(-1,0),(0,1),(0,-1)))/4
                        err += (rgb[1]-truth)**2
                        bilinear += (estimate-truth)**2
            assert sqrt(err/bilinear) < 0.16 and fringe < 0.001, (err, bilinear, fringe)
    print('PASS 5x5 MHC, six edge orientations and both phases without overshoot or zipper, resolution vs bilinear')


def check_shadows():
    for lens in LENSES:
        red, _, _, wb = lens
        rng = Random(1234)
        noise = [rng.randint(-14, 14) for _ in range(64*64//2)]
        noise += [-v for v in noise]
        rng.shuffle(noise)
        assert sum(noise) == 0
        def raw(x, y):
            word = 528*4 + round(6/wb[channel(x, y, red)]) + noise[(y%64)*64+x%64]
            return f32((word*0.25-528)/3567)
        assert min(raw(x, 0) for x in range(64)) < 0
        for n in (1, 3):
            values = [develop(lambda i, j: n*raw(i, j), x, y, lens, 0, n == 3)
                      for x in range(64) for y in range(64)]
            for stage in (0, 1):
                means = [sum(pair[stage][k] for pair in values)/len(values) for k in range(3)]
                assert max(means) < 0.001*n and max(means)-min(means) < 0.004, means
    print('PASS signed noisy black Bayer patch, both sensors and additive stacks')


def check_shoulder():
    assert natural(0) == 0 and abs(natural(2.2)-1) < 1e-9
    assert all(natural(i/100000) <= i/100000+1e-12 for i in range(1501))
    ev = [log2(natural(i/1000)/(i/1000)) for i in range(60, 281)]
    assert min(ev) > 0.35 and max(ev) < 0.45
    for x in (0.015, 0.06, 0.28, 0.65):
        eps = 1e-6
        assert abs((natural(x+eps)-2*natural(x)+natural(x-eps))/eps) < 0.0001
    for knee in (0.65, 0.78):
        ramp = [f32(shoulder(2.20*i/8191, knee)) for i in range(8192)]
        assert all(a < b for a, b in zip(ramp, ramp[1:]))
        for peak, clip in [(1.6162391, 0.83354), (1.4323016, 0.87716), (1.7509614, 0.83354)]:
            assert 0.90 < shoulder(peak/clip, knee) < 1
    bins = [0]*256
    last = -1
    for i in range(65537):
        y = natural(2.20*i/65536)
        assert y > last, (i, y, last)
        last = y
        encoded = 12.92*y if y <= 0.0031308 else 1.055*y**(1/2.4)-0.055
        bins[round(255*encoded)] += 1
    assert min(bins[239:]) > 0 and bins[239] < 1.05*max(bins[238], bins[240])
    print(f'PASS C1 shoulder, +{ev[0]:.3f} EV, codes 238..240 {bins[238:241]}, reaches 255')


def check_bulb_color():
    # The shutter and gain are fixed. More clean exposures should add
    # photons without progressively stripping the color of a midtone.
    for lens in LENSES:
        red, safe, clip, wb = lens
        patch = [0.22, 0.11, 0.04]
        def sample(x, y):
            return patch[channel(x, y, red)]
        single = develop(sample, 0, 0, lens, max(patch))[0]
        triple = develop(lambda x,y: 3*sample(x,y), 0, 0, lens, max(patch), True)[0]
        assert max(abs(3*a-b) for a,b in zip(single,triple)) < 1e-5
        assert max(triple)-min(triple) > 0.5
        assert max(recover(triple,clip,safe,clip))-min(recover(triple,clip,safe,clip)) == 0
    print('PASS chromatic additive Bulb midtones and transient sensor clip')


def check_chroma(toe=0.0042):
    # Check parity balance, noise attenuation and constant P3 luminance.
    for red, _, _, wb in LENSES:
        rng = Random(20261230)
        raw = [[0.018/wb[channel(x,y,red)] + rng.gauss(0,0.003*toe/0.0042)
                for x in range(48)] for y in range(48)]
        def sensor(x,y):
            return raw[47-abs(47-abs(y))][47-abs(47-abs(x))]
        kernel = [1,6,15,20,15,6,1] if red == 0 else [1,4,6,4,1]
        radius = len(kernel)//2
        assert sum(kernel[::2]) == sum(kernel[1::2])
        before = after = 0
        for y in range(48):
            for x in range(48):
                sites = [0]*4
                for j in range(-radius,radius+1):
                    for i in range(-radius,radius+1):
                        site = ((x+i)%2 + 2*((y+j)%2)) ^ red
                        sites[site] += kernel[i+radius]*kernel[j+radius]*sensor(x+i,y+j)/sum(kernel[::2])**2
                local = [sites[0]*wb[0],(sites[1]+sites[2])*wb[1]/2,sites[3]*wb[2]]
                rgb = demosaic(sensor,x,y,red,wb)
                p3 = [dot(row,rgb) for row in CCM]
                local = [dot(row,local) for row in CCM]
                confidence = smooth(toe,3*toe,max(local)-min(local))
                delta = [confidence*a-b for a,b in zip(local,p3)]
                d = [v-dot(delta,LUMA) for v in delta]
                spread = max(abs(sensor(x+i,y+j)-sensor(x,y)) for i,j in [(2,0),(-2,0),(0,2),(0,-2)])
                w = (1-smooth(4*toe,12*toe,spread))*(1-smooth(3*toe,9*toe,max(map(abs,d))))
                base = 0.86 if red == 0 else 0.42
                w *= base+(1-base)*smooth(0.001875,0.0042,toe)
                out = [a+w*b for a,b in zip(p3,d)]
                assert abs(dot(out,LUMA)-dot(p3,LUMA)) < 1e-9
                before += (max(p3)-min(p3))**2
                after += (max(out)-min(out))**2
        assert after < 0.75*before, (before,after)
    print(f'PASS signed chroma noise reduction at toe {toe} without changing linear luminance')


def verify_highlights():
    root = Path(__file__).resolve().parents[1]/'Metal'
    for name in ('Demosaic.metal', 'LongExpShaders.metal'):
        source = (root/name).read_text(encoding='utf-8')
        assert 'bayer::mhc(' not in source and 'bayer::recover(' not in source and '.sample(' not in source
    assert 'demosaicBayer' in (root/'Demosaic.metal').read_text()
    assert 'gainCode(' in (root/'LongExpShaders.metal').read_text()
    assert 'hdrGain(scene,sdr)' in (root/'BayerPipeline.h').read_text()
    print("Historical Build 12 reference vectors follow")
    check_detail()
    check_highlights()
    check_shadows()
    check_shoulder()
    check_bulb_color()
    check_chroma()
    check_chroma(0.001875)


if __name__ == '__main__':
    verify_highlights()
