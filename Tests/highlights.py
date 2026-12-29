"""Reference patch tests for the production P3 recovery and optical shoulder."""
from math import log2
from pathlib import Path


def smoothstep(a, b, x):
    t = max(0, min(1, (x-a)/(b-a)))
    return t*t*(3-2*t)


def natural(y, toe=0.001875):
    gain = 1 + 0.42*(1-smoothstep(0.22, 0.80, y))*y/(y+toe)
    v = y*gain
    return v if v <= 0.65 else 1-0.1225/(v-0.30)


def verify_highlights():
    shader = (Path(__file__).resolve().parents[1]/'Metal/Demosaic.metal').read_text(encoding='utf-8')
    for token in ('recoverChroma(c.transform * rgb, clipped)', 'float3(dot(linear, rawP3Y))',
                  'smoothstep(0.22f, 0.80f, light)', '0.42f', '0.1225f / (lifted - 0.30f)',
                  'return mapped + scale * chroma;'):
        assert token in shader, token
    weights = (0.2289746, 0.6917385, 0.0792869)
    def y(rgb):
        return sum(a*b for a, b in zip(rgb, weights))
    for clip, safe in [(0.83354, 0.78353), (0.87716, 0.82453)]:
        for rgb in [(1, 1, 1), (2.28, 1, 1.88), (0.87, 1, 3.41)]:
            last = prev_delta = 0
            for i in range(1, 10001):
                x = i/10000
                flat = [v*x for v in rgb]
                mask = smoothstep(safe, clip, x)
                recovered = [(1-mask)*v + mask*y(flat) for v in flat]
                assert abs(y(recovered)-y(flat)) < 1e-12
                assert max(recovered) <= max(flat)+1e-12
                if x >= clip:
                    assert max(recovered) == min(recovered)
                mapped = natural(y(recovered)/clip)
                delta = mapped-last
                assert 0 < delta < 0.0004, (x, delta)
                if safe-0.01 <= x <= clip+0.01:
                    assert abs(delta-prev_delta) < 1e-7, (x, delta)
                last, prev_delta = mapped, delta
        ev = log2(natural(0.18/clip)/(0.18/clip))
        assert 0.45 < ev < 0.55
        print(f'PASS strict highlight ramp through {safe} / {clip}, gray +{ev:.3f} EV')


if __name__ == '__main__':
    verify_highlights()
