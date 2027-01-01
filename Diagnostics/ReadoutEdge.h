#pragma once
#include <math.h>
#include <stdint.h>
#include <stddef.h>

// Five independent rows in 8-bit code units, including the high byte of P010.
typedef struct { double x; int sign; int peak; } LREdge;
static inline int LRGradient(const uint8_t *p, size_t stride, int x, int ten, int *votes) {
    int sum = 0, count = 0;
    for (int j=0;j<5;++j,p+=stride) {
        int d = p[(x+4)*(1+ten)+ten] - p[(x-4)*(1+ten)+ten];
        sum += d;
        count += (d>3) - (d< -3);
    }
    if (votes) *votes = count;
    return sum;
}

static inline LREdge LRFindEdge(const uint8_t *p, size_t stride, int width, int ten,
                                double nearX, int radius, int polarity, int threshold) {
    LREdge edge = {0,0,0};
    int center = (int)nearX, start = center-radius, end = center+radius+1;
    if (start<5) start=5;
    if (end>width-5) end=width-5;
    int at = 0;
    double best = 0;
    for (int x=start;x<end;++x) {
        int votes;
        int d = LRGradient(p,stride,x,ten,&votes);
        int sign = d>0 ? 1 : -1;
        int strength = d*sign;
        if (strength<threshold || (polarity && sign!=polarity) || votes*sign<4) continue;
        // Prefer the predicted edge over a strong but distant monitor bezel.
        double distance = (x-nearX)/32.0;
        double score = polarity ? strength/(1+distance*distance) : strength;
        if (score>best) {
            edge.peak=strength;
            edge.sign=sign;
            best=score;
            at=x;
        }
    }
    if (!edge.sign) return edge;
    double weighted=0, mass=0;
    int floorCode = edge.peak/8 > threshold/4 ? edge.peak/8 : threshold/4;
    for (int x=at-14;x<=at+14;++x) {
        if (x<5 || x>=width-5) continue;
        int weight=edge.sign*LRGradient(p,stride,x,ten,NULL)-floorCode;
        if (weight>0) { weighted+=x*weight; mass+=weight; }
    }
    if (mass>0) edge.x=weighted/mass;
    else edge.sign=0;
    return edge;
}

static inline double LRTrackPrediction(double lastX,double v,double dt,int width) {
    double dx=fmax(-6000.0,fmin(6000.0,v))*dt;
    return fmax(0.0,fmin(width-1.0,lastX+dx));
}
