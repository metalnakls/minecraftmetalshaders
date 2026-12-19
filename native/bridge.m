#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <math.h>

// All objects are created on Horizon's device. Nothing here submits or presents.
@interface MCRMetalBloom : NSObject
@property id<MTLDevice> device;
@property id<MTLLibrary> library;
@property id<MTLRenderPipelineState> decode, down0, down, up, compose, composeHalf, enlarge, skyLutPipeline;
@property id<MTLRenderPipelineState> skyBackground, dimensionFog, skyNoiseBake;
@property id<MTLComputePipelineState> histogram, exposure;
@property id<MTLTexture> atmosphere, skyNoise, dimensionCopy, paintTensor;
@property id<MTLRenderPipelineState> paintTensorPipeline, fogMarch;
@property id<MTLTexture> fogWeather, fogNoise, fogScatter, aurora;
@property id<MTLRenderPipelineState> auroraPipeline;
@property id<MTLBuffer> gpu;
@property NSArray<id<MTLTexture>> *levels, *ups;
@property id<MTLTexture> linear;
@property MTLPixelFormat skyFormat, dimensionFogFormat;
@property NSUInteger width, height;
@property MTLPixelFormat format;
@end
@implementation MCRMetalBloom
@end

static NSString *adapter = @"\n"
"static_assert(sizeof(ShadeLook) == 1280);\n"
"struct HZParams { float strength; uint linearInput; uint outputEncoding; float nearWeight; float halation; float peak; uint tone; uint grade; uint expose; float hdrSceneBrightness; uint scaled; };\n"
"fragment float4 hz_sky_background(ShadeFsOut in [[stage_in]], texture2d<half> lut [[texture(0)]], texture2d<half> aurora [[texture(1)]], constant uint &linearOutput [[buffer(0)]], constant ShadeFrame &F [[buffer(16)]], constant ShadeLook &L [[buffer(17)]]) {\n"
" float2 ndc = float2(in.uv.x * 2.0 - 1.0, 1.0 - in.uv.y * 2.0);\n"
" float3 dir = normalize(shadeViewRay(ndc, F.invViewProj));\n"
" float pixelAngle = 2.0 * atan(1.0 / max(abs(F.proj[1][1]), 1e-3)) * F.screen.w;\n"
// The celestial feature bit is off. Horizon draws the moon and stars over this pass.
" int dimension = shadeDimKind(L);\n"
" float3 c;\n"
" if (dimension == 1) c = shadeDimsFog(float3(0.0), float3(0.0), false, F, L, 1.0, false, lut);\n"
" else if (dimension != 0) c = shadeEndSky(dir, F, L, lut, pixelAngle);\n"
" else {\n"
"  c = shadeSkyRadiance2(dir, lut, shadeLinearClamp, F, L, lut, pixelAngle);\n"
"  if (L.night.z > 0.002) c += float3(aurora.sample(shadeLinearClamp, in.uv, level(0.0)).rgb);\n"
"  c *= F.time.z;\n"
" }\n"
" c = clamp(c, 0.0, 60000.0);\n"
" return float4(linearOutput ? c : pow(c, float3(1.0 / 2.2)), 1.0); }\n"
"fragment half4 hz_aurora(ShadeFsOut in [[stage_in]], texture2d<half> noise [[texture(0)]], constant ShadeFrame &F [[buffer(16)]], constant ShadeLook &L [[buffer(17)]]) {\n"
" float2 ndc = float2(2.0 * in.uv.x - 1.0, 1.0 - 2.0 * in.uv.y);\n"
" float3 dir = normalize(shadeViewRay(ndc, F.invViewProj));\n"
" float2 q = dir.xz / max(dir.y, 0.05);\n"
" float footprint = max(max(length(dfdx(q)), length(dfdy(q))), 1e-6);\n"
" return half4(half3(shadeAurora(dir, F, L, noise, in.position.xy, footprint)), 1.0h); }\n"
"fragment float4 hz_atmosphere_overlay(ShadeFsOut in [[stage_in]], texture2d<float> scene [[texture(0)]], depth2d<float> depth [[texture(1)]], texture2d<half> noise [[texture(2)]], texture2d<half> paintSource [[texture(3)]], texture2d<half> fog [[texture(4)]], constant float4 *settings [[buffer(0)]], constant ShadeFrame &F [[buffer(16)]], constant ShadeLook &L [[buffer(17)]]) {\n"
" uint2 pixel = uint2(in.position.xy);\n"
" float4 color = scene.read(pixel);\n"
" float d = depth.read(pixel);\n"
" bool linear = settings[3].x > 0.5;\n"
" float2 ndc = float2(in.uv.x * 2.0 - 1.0, 1.0 - in.uv.y * 2.0);\n"
" if (settings[3].y > 0.5) {\n"
"  float4 point = F.invViewProj * float4(ndc, d > 0.0 ? d : 0.5, 1.0);\n"
"  float3 relative = point.xyz / point.w - shadeEye(F.invViewProj);\n"
"  float distance = length(relative);\n"
"  float3 c = max(color.rgb, 0.0);\n"
"  if (!linear) c = pow(c, float3(2.2));\n"
"  float3 direction = relative / max(distance, 1e-6);\n"
"  if (settings[2].y > 0.0) c = hzPaintScene(in, paintSource, noise, settings[2], d > 0.0 ? distance : 1e4, c, linear);\n"
"  if (settings[1].y > 0.0 && d <= 0.0 && direction.y > 0.0) {\n"
"   float4 stroke = shadePaintSkyStrokes(direction, settings[1].x, settings[1].z);\n"
"   c = mix(c, c * stroke.rgb, stroke.w * settings[1].y * smoothstep(0.03, 0.12, direction.y));\n"
"  }\n"
"  if (settings[3].z > 0.5) {\n"
"   float4 fogLight = hzUpsampleFog(fog, depth, in.uv, d);\n"
"   c = c * fogLight.a + fogLight.rgb;\n"
"  }\n"
"  if (settings[0].w > 0.0) c = hzRainbow(c, direction, distance, d <= 0.0, settings[0], F);\n"
"  c = clamp(c, 0.0, 60000.0);\n"
"  return float4(linear ? c : pow(c, float3(1.0 / 2.2)), color.a);\n"
" }\n"
" if (d <= 0.0) return color;\n"
" float4 point = F.invViewProj * float4(ndc, d, 1.0);\n"
" float3 relative = point.xyz / point.w;\n"
" if (shadeDimKind(L) == 1) {\n"
"  int2 shifted = int2(pixel) + int2(round(shadeShimmer(in.uv, length(relative), F, noise)));\n"
"  uint2 sampleAt = uint2(clamp(shifted, int2(0), int2(scene.get_width(), scene.get_height()) - 1));\n"
"  color = scene.read(sampleAt);\n"
" }\n"
" float3 c = max(color.rgb, 0.0);\n"
" if (!linear) c = pow(c, float3(2.2));\n"
" c = max(float3(0.0), shadeDimsFog(c, relative, true, F, L, 1.0, false, noise));\n"
" return float4(linear ? c : pow(c, float3(1.0 / 2.2)), color.a); }\n"
"fragment half4 hz_decode(ShadeFsOut in [[stage_in]], texture2d<float> scene [[texture(0)]], constant HZParams &p [[buffer(0)]], constant ShadeGpu &g [[buffer(18)]]) {\n"
" float3 c = max(scene.sample(shadeLinearClamp, in.uv).rgb, 0.0);\n"
" if (!p.linearInput) c = pow(c, float3(2.2));\n"
" if (p.expose != 0) c *= max(g.exposure.x, 1e-6);\n"
" return half4(half3(min(c, 30000.0)), 1.0h); }\n"
"fragment half4 hz_enlarge(ShadeFsOut in [[stage_in]], texture2d<half> scene [[texture(0)]]) {\n"
" float2 size = float2(scene.get_width(), scene.get_height());\n"
" float2 texel = in.uv * size - 0.5;\n"
" float2 weight = smoothstep(0.0, 1.0, fract(texel));\n"
" return scene.sample(shadeLinearClamp, (floor(texel) + weight + 0.5) / size); }\n"
"fragment float4 hz_compose(ShadeFsOut in [[stage_in]], texture2d<float> scene [[texture(0)]], texture2d<half> blurred [[texture(1)]], texture2d<half> bloom0 [[texture(2)]], constant HZParams &p [[buffer(0)]], constant ShadeLook &L [[buffer(17)]], constant ShadeGpu &g [[buffer(18)]]) {\n"
" float4 original = scene.read(uint2(in.position.xy));\n"
// Recover local contrast at world resolution before bloom and the display curve.
" if (p.scaled != 0) {\n"
"  int2 px = int2(in.position.xy), last = int2(scene.get_width(), scene.get_height()) - 1;\n"
"  float3 n = scene.read(uint2(min(px + int2(0,1), last))).rgb;\n"
"  float3 s = scene.read(uint2(max(px - int2(0,1), 0))).rgb;\n"
"  float3 e = scene.read(uint2(min(px + int2(1,0), last))).rgb;\n"
"  float3 w = scene.read(uint2(max(px - int2(1,0), 0))).rgb;\n"
"  float3 lo = min(original.rgb, min(min(n,s),min(e,w)));\n"
"  float3 hi = max(original.rgb, max(max(n,s),max(e,w)));\n"
"  original.rgb = clamp(original.rgb + 0.6 * (original.rgb - (n+s+e+w)*0.25), lo, hi);\n"
" }\n"
" float3 c = max(original.rgb, 0.0); if (!p.linearInput) c = pow(c, float3(2.2));\n"
" float exposure = p.expose != 0 ? max(g.exposure.x, 1e-6) : 1.0;\n"
" c *= exposure;\n"
" float3 nearBloom = float3(bloom0.sample(shadeLinearClamp, in.uv).rgb);\n"
" float3 b = float3(blurred.sample(shadeLinearClamp, in.uv).rgb) + nearBloom * p.nearWeight;\n"
" c = shadeBloomComposite(c, b, nearBloom, p.strength, p.halation);\n"
" if (p.grade != 0) {\n"
"  float lum = shadeLuma(c) / exposure;\n"
"  c = shadeLowLightColour(c, lum, L);\n"
"  float2 r = (in.uv - 0.5) * float2(float(scene.get_width()) / float(scene.get_height()), 1.0);\n"
"  float vr = pow(saturate(length(r) * 1.25), 2.4);\n"
"  c *= 1.0 - L.user0.y * vr * (1.0 - smoothstep(0.002, 0.02, max(lum, 0.0)));\n"
"  float Y = shadeLuma(c); float mx = max(max(c.r,c.g),c.b), mn = min(min(c.r,c.g),c.b);\n"
"  float chroma = (mx-mn)/max(mx,1e-4);\n"
"  c = max(Y + (c-Y) * (1.0 + L.grade0.z * (1.0 - saturate(chroma/0.6))), 0.0);\n"
" }\n"
" if (p.tone != 0) {\n"
"  float3 y;\n"
"  if (p.peak <= 1.0) y = shadeDisplayFinal(c, L);\n"
"  else {\n"
"   float3 inputGrade = max(shadeRows(L.gradeIn, c * p.hdrSceneBrightness), 0.0);\n"
"   float3 graded = shadeLottes(inputGrade, L.tonemap);\n"
"   y = max(shadeRows(L.gradeOut, graded), 0.0);\n"
"   y = max(y * L.grade3.rgb + L.grade2.rgb, 0.0);\n"
"   y = shadeHueKeep(inputGrade, y, L.lookEm.y, p.peak, c);\n"
"   y = shadeBlackFloor(y, L.grade2.w);\n"
"  }\n"
"  if (p.peak <= 1.0) y = shadeBlackFloor(y, L.grade2.w);\n"
"  else {\n"
"   // Ease the last few percent into peak, scaling RGB together to preserve hue.\n"
"   float v = max(max(y.r, y.g), y.b) / p.peak;\n"
"   float t = max(v - 0.97, 0.0);\n"
"   y *= (0.97 + 0.03 * t * rsqrt(0.0009 + t * t)) / max(0.97, v);\n"
"  }\n"
"  y = max(y, 0.0);\n"
"  if (p.outputEncoding == 1) y = shadeLinearToSrgbExact(saturate(y));\n"
"  else if (p.outputEncoding == 2) y = pow(y, float3(1.0 / 2.2));\n"
"  return float4(y, original.a);\n"
" }\n"
// A layered HDR frame already has a display curve. Only apply the scene grade here.
" if (p.grade != 0) c = max(shadeRows(L.gradeOut, shadeRows(L.gradeIn, c)), 0.0);\n"
" if (p.outputEncoding != 0) c = pow(max(c, 0.0), float3(1.0/2.2));\n"
" return float4(c, original.a); }\n";

static id<MTLRenderPipelineState> pipeline(MCRMetalBloom *b, NSString *name, MTLPixelFormat format, NSError **error) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.label = [@"Native Metal Bloom / " stringByAppendingString:name];
    d.vertexFunction = [b.library newFunctionWithName:[name isEqualToString:@"shade_lut_fs"] ? @"shade_lut_vs" : @"shade_fs_vs"];
    d.fragmentFunction = [b.library newFunctionWithName:name];
    d.colorAttachments[0].pixelFormat = format;
    return [b.device newRenderPipelineStateWithDescriptor:d error:error];
}
static void failure(NSError *e, char *error, size_t cap) {
    snprintf(error, cap, "%s", e ? e.localizedDescription.UTF8String : "Metal pipeline creation failed");
}
void *hz_bloom_new(void *device, const char *source, char *error, size_t cap) {
    @autoreleasepool {
        MCRMetalBloom *b = [MCRMetalBloom new]; b.device = (__bridge id<MTLDevice>)device;
        MTLCompileOptions *o = [MTLCompileOptions new]; o.languageVersion = MTLLanguageVersion3_0;
        NSError *e = nil;
        NSString *code = [[NSString stringWithUTF8String:source] stringByAppendingString:adapter];
        b.library = [b.device newLibraryWithSource:code options:o error:&e];
        if (!b.library) { failure(e,error,cap); return NULL; }
        b.decode = pipeline(b,@"hz_decode",MTLPixelFormatRGBA16Float,&e);
        b.down0 = pipeline(b,@"shade_bloom_down0",MTLPixelFormatRGBA16Float,&e);
        b.down = pipeline(b,@"shade_bloom_down",MTLPixelFormatRGBA16Float,&e);
        b.up = pipeline(b,@"shade_bloom_up",MTLPixelFormatRGBA16Float,&e);
        b.skyLutPipeline = pipeline(b,@"shade_lut_fs",MTLPixelFormatRGBA16Float,&e);
        b.histogram = [b.device newComputePipelineStateWithFunction:[b.library newFunctionWithName:@"shade_histogram"] error:&e];
        b.exposure = [b.device newComputePipelineStateWithFunction:[b.library newFunctionWithName:@"shade_exposure"] error:&e];
        if (!b.decode || !b.down0 || !b.down || !b.up || !b.skyLutPipeline || !b.histogram || !b.exposure) {
            failure(e,error,cap);
            return NULL;
        }
        b.gpu = [b.device newBufferWithLength:16384 options:MTLResourceStorageModeShared];
        if (!b.gpu) { snprintf(error,cap,"Metal bloom GPU state allocation failed"); return NULL; }
        memset(b.gpu.contents,0,b.gpu.length);
        // ShadeGpu.exposure starts neutral, as in the original HDR world.
        float *gpu = b.gpu.contents;
        gpu[176 / 4] = gpu[176 / 4 + 1] = gpu[176 / 4 + 2] = 1.0f;
        return (__bridge_retained void *)b;
    }
}
void hz_bloom_free(void *p) { if (p) { id object = CFBridgingRelease(p); (void)object; } }
static id<MTLTexture> texture(MCRMetalBloom *b, NSUInteger w, NSUInteger h) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    return [b.device newTextureWithDescriptor:d];
}
int hz_bloom_prepare(void *p, void *target, char *error, size_t cap) {
    @autoreleasepool {
        MCRMetalBloom *b = (__bridge MCRMetalBloom *)p;
        id<MTLTexture> t = (__bridge id<MTLTexture>)target;
        MTLPixelFormat format = t.pixelFormat;
        if (format == MTLPixelFormatBGRA8Unorm_sRGB) format = MTLPixelFormatBGRA8Unorm;
        if (format == MTLPixelFormatRGBA8Unorm_sRGB) format = MTLPixelFormatRGBA8Unorm;
        NSError *e = nil;
        if (!b.compose || b.format != format) {
            id<MTLRenderPipelineState> compose = pipeline(b,@"hz_compose",format,&e);
            if (!compose) { failure(e,error,cap); return 0; }
            id<MTLRenderPipelineState> enlarge = pipeline(b,@"hz_enlarge",format,&e);
            id<MTLRenderPipelineState> halfOutput = format == MTLPixelFormatRGBA16Float
                ? compose : pipeline(b,@"hz_compose",MTLPixelFormatRGBA16Float,&e);
            if (!enlarge || !halfOutput) { failure(e,error,cap); return 0; }
            b.compose = compose; b.composeHalf = halfOutput; b.enlarge = enlarge; b.format = format;
        }
        return 1;
    }
}
// Allocate against the resolved scene, which can resize independently of the
// presentation target under dynamic resolution. Keep the last valid set on failure.
static int prepareScene(MCRMetalBloom *b, id<MTLTexture> t) {
    @autoreleasepool {
        if (b.width == t.width && b.height == t.height && b.linear) return 1;
        id<MTLTexture> linear = texture(b,t.width,t.height);
        NSMutableArray *levels = [NSMutableArray new], *ups = [NSMutableArray new];
        NSUInteger w=t.width,h=t.height;
        for (int i=0;i<7;i++) {
            w=MAX(1,w/2); h=MAX(1,h/2);
            id<MTLTexture> down=texture(b,w,h), up=texture(b,w,h);
            if (!down || !up || !linear) { return 0; }
            [levels addObject:down]; [ups addObject:up];
        }
        b.linear=linear; b.levels=levels; b.ups=ups; b.width=t.width; b.height=t.height;
        return 1;
    }
}
static void pass(id<MTLCommandBuffer> cb, id<MTLRenderPipelineState> pso, id<MTLTexture> target,
                 NSArray<id<MTLTexture>> *inputs, const void *params, NSUInteger length, id<MTLBuffer> gpu,
                 const void *look, NSUInteger lookLength, const void *frame) {
    MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
    d.colorAttachments[0].texture=target;
    d.colorAttachments[0].loadAction=MTLLoadActionDontCare;
    d.colorAttachments[0].storeAction=MTLStoreActionStore;
    id<MTLRenderCommandEncoder> r=[cb renderCommandEncoderWithDescriptor:d];
    r.label=pso.label; [r setRenderPipelineState:pso];
    for(NSUInteger i=0;i<inputs.count;i++) [r setFragmentTexture:inputs[i] atIndex:i];
    if(params) [r setFragmentBytes:params length:length atIndex:0];
    if(look) [r setFragmentBytes:look length:lookLength atIndex:17];
    if(frame) [r setFragmentBytes:frame length:1024 atIndex:16];
    if(gpu) [r setFragmentBuffer:gpu offset:0 atIndex:18];
    [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [r endEncoding];
}
static void blackbody(float kelvin, float *out) {
    const float wavelength[3] = {610e-9f,550e-9f,465e-9f};
    for (int i=0;i<3;i++) {
        double l=wavelength[i];
        out[i]=(float)(1.0/(pow(l,5.0)*(exp(1.4388e-2/(l*kelvin))-1.0)));
    }
    float lum=out[0]*0.2126f+out[1]*0.7152f+out[2]*0.0722f;
    for(int i=0;i<3;i++) out[i]/=lum;
}
// ShadeLook.java's Epic display curve, packed at shade_look.metal's original offsets.
enum { HZLookBytes = 1280 }; // ShadeLook without MCOPT_GI
static void fillLook(float *l, const float *tone) {
    memset(l,0,HZLookBytes);
    const float peak=fmaxf(tone[0],1.0f), a=tone[1], d=0.97f;
    const double white=12.0*sqrt(peak), ma=pow(0.18,a), mad=pow(0.18,a*d);
    const double b=(pow(white,a)/peak-ma/0.20)/(pow(white,a*d)-mad);
    l[384/4+0]=a; l[384/4+1]=d; l[384/4+2]=(float)b;
    l[384/4+3]=(float)(ma/0.20-mad*b);
    l[400/4]=peak;
    l[1248/4+1]=0.6f; // ShadeLook.PRESET_HUE_KEEP across all four upstream profiles
    l[256/4+1]=0.034906586f; // source sun disc radius (2 degrees)
    l[256/4+2]=0.01134464f;  // moon disc radius (0.65 degree)
    l[320/4+2]=tone[5];
    l[336/4+3]=tone[6];
    l[352/4+3]=0.0f; // Camera black stays zero. Minimum illumination belongs to the surface.
    l[368/4]=l[368/4+1]=l[368/4+2]=1.0f;
    l[624/4+3]=tone[8];
    l[1024/4+1]=tone[7];
    l[1120/4]=l[1120/4+1]=l[1120/4+2]=1.0f; // neutral look2b sky gain
    l[1152/4+3]=tone[12]; // fantasyPost.w: pastel sky
    for(int c=0;c<3;c++) { l[640/4+c]=1.0f; l[656/4+c]=1.0f; }
    l[640/4+3]=1.0f; // source M3 sunset art path
    const float weights[3]={0.2126f,0.7152f,0.0722f};
    float target[3], d65[3], gain[3];
    float mired=1e6f/6504.0f+tone[3];
    blackbody(1e6f/fmaxf(mired,20.0f),target); blackbody(6504.0f,d65);
    float lum=0.0f;
    for(int i=0;i<3;i++) gain[i]=1.0f+0.5f*(target[i]/d65[i]-1.0f);
    gain[1] *= 1.0f - 0.06f * tone[9];
    for(int i=0;i<3;i++) lum+=gain[i]*weights[i];
    for(int i=0;i<3;i++) gain[i]/=lum;
    const float in=fmaxf(0.05f,tone[2]*(1.0f-tone[11])),out=1.0f/(1.0f-0.6f*tone[11]);
    for(int r=0;r<3;r++) for(int c=0;c<3;c++) {
        l[816/4+r*4+c]=((1.0f-in)*weights[c]+(r==c?in:0.0f))*gain[c];
        l[864/4+r*4+c]=(1.0f-out)*weights[c]+(r==c?out:0.0f);
    }
}
// ShadeLook.SKY_GOLD from the source preset. This profile disables its rose overlay.
static void fillSkyGrade(float *look, const float *frame) {
    static const float gold[][7] = {
        {-6, 1, 1, 1, 1, 1, 1},
        {-2, 1.10f, 0.94f, 0.96f, 1.08f, 0.93f, 1.02f},
        { 2, 1.16f, 0.97f, 0.84f, 1.12f, 0.94f, 0.98f},
        { 8, 1.13f, 0.99f, 0.87f, 1.08f, 0.97f, 0.98f},
        {16, 1.08f, 1.00f, 0.92f, 1.04f, 0.99f, 0.99f},
        {28, 1.03f, 1.00f, 0.97f, 1.01f, 1.00f, 1.00f},
        {40, 1, 1, 1, 1, 1, 1},
    };
    float elevation = asinf(fminf(1, fmaxf(-1, frame[480/4 + 3]))) * (180.0f / (float)M_PI);
    if (elevation < gold[0][0] || elevation >= gold[6][0]) return;
    float weight = (frame[480/4] > 0 ? 0.7f : 1.0f) * (1.0f - frame[880/4]);
    for (int row = 0; row < 6; row++) {
        if (elevation >= gold[row + 1][0]) continue;
        float t = (elevation - gold[row][0]) / (gold[row + 1][0] - gold[row][0]);
        for (int c = 0; c < 3; c++) {
            float horizon = gold[row][c + 1] * (1.0f - t) + gold[row + 1][c + 1] * t;
            float zenith = gold[row][c + 4] * (1.0f - t) + gold[row + 1][c + 4] * t;
            look[640/4 + c] = 1.0f + (horizon - 1.0f) * weight;
            look[656/4 + c] = 1.0f + (zenith - 1.0f) * weight;
        }
        break;
    }
}
int hz_sky_lut_encode(void *p, void *command, void *target, const float *frame, const float *tone) {
    @autoreleasepool {
        MCRMetalBloom *b=(__bridge MCRMetalBloom *)p;
        id<MTLCommandBuffer> cb=(__bridge id<MTLCommandBuffer>)command;
        id<MTLTexture> dst=(__bridge id<MTLTexture>)target;
        if (!cb || !dst || dst.width != 128 || dst.height != 80 || dst.pixelFormat != MTLPixelFormatRGBA16Float) return 0;
        float look[HZLookBytes/4]; fillLook(look,tone); fillSkyGrade(look,frame);
        MTLRenderPassDescriptor *d=[MTLRenderPassDescriptor renderPassDescriptor];
        d.colorAttachments[0].texture=dst;
        d.colorAttachments[0].loadAction=MTLLoadActionDontCare;
        d.colorAttachments[0].storeAction=MTLStoreActionStore;
        id<MTLRenderCommandEncoder> r=[cb renderCommandEncoderWithDescriptor:d];
        r.label=@"Original Metal atmosphere LUT";
        [r setRenderPipelineState:b.skyLutPipeline];
        [r setFragmentBytes:frame length:1024 atIndex:16];
        [r setFragmentBytes:look length:sizeof(look) atIndex:17];
        [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [r endEncoding];
        NSArray *keep=@[b,b.skyLutPipeline,dst];
        [cb addCompletedHandler:^(id<MTLCommandBuffer> completed) { (void)completed; (void)[keep count]; }];
        return 1;
    }
}
// The alpha of the original Milky Way texture stores the dimension noise.
static BOOL prepareSkyNoise(MCRMetalBloom *b, id<MTLCommandBuffer> cb) {
    if (b.skyNoise) return YES;
    id<MTLRenderPipelineState> bake = pipeline(b, @"shade_milkyway_bake", MTLPixelFormatRGBA16Float, nil);
    id<MTLTexture> noise = texture(b, 1024, 512);
    if (!bake || !noise) return NO;
    b.skyNoiseBake = bake;
    b.skyNoise = noise;
    pass(cb, bake, noise, @[], NULL, 0, nil, NULL, 0, NULL);
    return YES;
}
static void fillDimensionLook(float *look, const float *dimension) {
    memcpy(look + 752 / 4, dimension, 4 * sizeof(float));
    memcpy(look + 768 / 4, dimension + 4, 4 * sizeof(float));
    look[704 / 4] = dimension[8];
}

int hz_sky_background_encode(void *p, void *command, void *target, const float *frame,
                             const float *tone, const float *dimension, unsigned linearOutput) {
    @autoreleasepool {
        MCRMetalBloom *b = (__bridge MCRMetalBloom *)p;
        id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)command;
        id<MTLTexture> dst = (__bridge id<MTLTexture>)target;
        if (!cb || !dst) return 0;
        if (!b.skyBackground || b.skyFormat != dst.pixelFormat) {
            b.skyBackground = pipeline(b, @"hz_sky_background", dst.pixelFormat, nil);
            b.skyFormat = dst.pixelFormat;
        }
        if (!b.skyBackground) return 0;
        const BOOL dimensionSky = dimension[3] != 0.0f;
        if (dimensionSky) {
            if (!prepareSkyNoise(b, cb)) return 0;
        } else {
            if (!b.atmosphere) b.atmosphere = texture(b, 128, 80);
            if (!b.atmosphere || !hz_sky_lut_encode(p, command, (__bridge void *)b.atmosphere, frame, tone)) return 0;
        }
        id<MTLTexture> skyData = dimensionSky ? b.skyNoise : b.atmosphere;
        float look[HZLookBytes / 4];
        fillLook(look, tone);
        if (dimensionSky) fillDimensionLook(look, dimension);
        id<MTLTexture> aurora = skyData;
        if (!dimensionSky && frame[880 / 4 + 3] > 0.002f) {
            NSUInteger w = MAX(1, (dst.width + 3) / 4), h = MAX(1, (dst.height + 3) / 4);
            if (!b.aurora || b.aurora.width != w || b.aurora.height != h)
                b.aurora = texture(b, w, h);
            if (!b.auroraPipeline)
                b.auroraPipeline = pipeline(b, @"hz_aurora", MTLPixelFormatRGBA16Float, nil);
            if (!b.aurora || !b.auroraPipeline || !prepareSkyNoise(b, cb)) return 0;
            look[672 / 4 + 2] = frame[880 / 4 + 3];
            look[704 / 4] = frame[864 / 4 + 1];
            aurora = b.aurora;
            pass(cb, b.auroraPipeline, aurora, @[b.skyNoise], NULL, 0, nil, look, sizeof(look), frame);
        }
        MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
        d.colorAttachments[0].texture = dst;
        d.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        d.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:d];
        if (!r) return 0;
        r.label = dimensionSky ? @"Original Metal dimension sky" : @"Original Metal sky and sun";
        [r setRenderPipelineState:b.skyBackground];
        [r setFragmentTexture:skyData atIndex:0];
        [r setFragmentTexture:aurora atIndex:1];
        [r setFragmentBytes:&linearOutput length:sizeof(linearOutput) atIndex:0];
        [r setFragmentBytes:frame length:1024 atIndex:16];
        [r setFragmentBytes:look length:sizeof(look) atIndex:17];
        [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [r endEncoding];
        NSArray *keep = @[b.skyBackground, skyData, aurora, dst];
        [cb addCompletedHandler:^(id<MTLCommandBuffer> completed) { (void)completed; (void)[keep count]; }];
        return 1;
    }
}
static BOOL prepareFogNoise(MCRMetalBloom *b, id<MTLCommandBuffer> cb) {
    if (b.fogNoise && b.fogWeather) return YES;
    id<MTLDevice> dev = b.device;
    id<MTLComputePipelineState> noise = [dev newComputePipelineStateWithFunction:
        [b.library newFunctionWithName:@"cloud_bake_noise"] error:nil];
    id<MTLComputePipelineState> weather = [dev newComputePipelineStateWithFunction:
        [b.library newFunctionWithName:@"cloud_bake_weather"] error:nil];
    if (!noise || !weather) return NO;
    MTLTextureDescriptor *n = [MTLTextureDescriptor new];
    n.textureType = MTLTextureType3D;
    n.pixelFormat = MTLPixelFormatRGBA8Unorm;
    n.width = n.height = n.depth = 64;
    n.mipmapLevelCount = 7;
    n.storageMode = MTLStorageModePrivate;
    n.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    MTLTextureDescriptor *w = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
        width:512 height:512 mipmapped:YES];
    w.storageMode = n.storageMode;
    w.usage = n.usage;
    id<MTLTexture> noiseTexture = [dev newTextureWithDescriptor:n];
    id<MTLTexture> weatherTexture = [dev newTextureWithDescriptor:w];
    if (!noiseTexture || !weatherTexture) return NO;
    id<MTLComputeCommandEncoder> compute = [cb computeCommandEncoder];
    if (!compute) return NO;
    [compute setComputePipelineState:noise];
    [compute setTexture:noiseTexture atIndex:0];
    [compute dispatchThreads:MTLSizeMake(64, 64, 64) threadsPerThreadgroup:MTLSizeMake(4, 4, 4)];
    [compute setComputePipelineState:weather];
    [compute setTexture:weatherTexture atIndex:0];
    [compute dispatchThreads:MTLSizeMake(512, 512, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [compute endEncoding];
    id<MTLBlitCommandEncoder> mipmaps = [cb blitCommandEncoder];
    if (!mipmaps) return NO;
    [mipmaps generateMipmapsForTexture:noiseTexture];
    [mipmaps generateMipmapsForTexture:weatherTexture];
    [mipmaps endEncoding];
    b.fogNoise = noiseTexture;
    b.fogWeather = weatherTexture;
    return YES;
}

int hz_atmosphere_overlay_encode(void *p, void *command, void *target, void *worldDepth,
                            const float *frame, const float *dimension, const float *overlay, unsigned linear) {
    @autoreleasepool {
        MCRMetalBloom *b = (__bridge MCRMetalBloom *)p;
        id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)command;
        id<MTLTexture> dst = (__bridge id<MTLTexture>)target;
        id<MTLTexture> depth = (__bridge id<MTLTexture>)worldDepth;
        if (!cb || !dst || !depth || (dimension[3] == 0.0f && !overlay) ||
            dst.width != depth.width || dst.height != depth.height) return 0;
        if (!b.dimensionFog || b.dimensionFogFormat != dst.pixelFormat) {
            b.dimensionFog = pipeline(b, @"hz_atmosphere_overlay", dst.pixelFormat, nil);
            b.dimensionFogFormat = dst.pixelFormat;
        }
        if (!b.dimensionFog || (!overlay && !prepareSkyNoise(b, cb))) return 0;
        id<MTLTexture> copy = b.dimensionCopy;
        if (!copy || copy.width != dst.width || copy.height != dst.height || copy.pixelFormat != dst.pixelFormat) {
            MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:dst.pixelFormat
                width:dst.width height:dst.height mipmapped:NO];
            desc.storageMode = MTLStorageModePrivate;
            desc.usage = MTLTextureUsageShaderRead;
            copy = [b.device newTextureWithDescriptor:desc];
            b.dimensionCopy = copy;
        }
        if (!copy) return 0;
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        if (!blit) return 0;
        const MTLOrigin origin = MTLOriginMake(0, 0, 0);
        [blit copyFromTexture:dst sourceSlice:0 sourceLevel:0 sourceOrigin:origin
                   sourceSize:MTLSizeMake(dst.width, dst.height, 1)
                    toTexture:copy destinationSlice:0 destinationLevel:0 destinationOrigin:origin];
        [blit endEncoding];

        float look[HZLookBytes / 4] = {0};
        fillDimensionLook(look, dimension);
        float settings[16] = {0};
        if (overlay) memcpy(settings, overlay, 12 * sizeof(float));
        settings[12] = linear != 0;
        settings[13] = overlay != NULL;
        id<MTLTexture> noise = overlay ? copy : b.skyNoise;
        if (settings[9] > 0.0f) {
            NSUInteger w = MAX(1, (dst.width + 1) / 2), h = MAX(1, (dst.height + 1) / 2);
            if (!b.paintTensor || b.paintTensor.width != w || b.paintTensor.height != h)
                b.paintTensor = texture(b, w, h);
            if (!b.paintTensorPipeline)
                b.paintTensorPipeline = pipeline(b, @"shade_painterly_tensor", MTLPixelFormatRGBA16Float, nil);
            if (!b.paintTensor || !b.paintTensorPipeline) return 0;
            float input[4] = {1.0f / dst.width, 1.0f / dst.height, settings[12], 0.0f};
            pass(cb, b.paintTensorPipeline, b.paintTensor, @[copy], input, sizeof(input), nil, NULL, 0, NULL);
            noise = b.paintTensor;
        }
        id<MTLTexture> fog = copy;
        if (overlay && overlay[16] > 0.0f) {
            if (!prepareFogNoise(b, cb)) return 0;
            float params[44];
            memcpy(params, overlay + 12, sizeof(params));
            NSUInteger w = MAX(1, lroundf(dst.width * params[0]));
            NSUInteger h = MAX(1, lroundf(dst.height * params[0]));
            if (!b.fogScatter || b.fogScatter.width != w || b.fogScatter.height != h)
                b.fogScatter = texture(b, w, h);
            if (!b.fogMarch)
                b.fogMarch = pipeline(b, @"hz_fog_march", MTLPixelFormatRGBA16Float, nil);
            if (!b.fogScatter || !b.fogMarch) return 0;
            params[0] = w; params[1] = h; params[2] = dst.width; params[3] = dst.height;
            fog = b.fogScatter;
            pass(cb, b.fogMarch, fog, @[depth, b.fogWeather, b.fogNoise], params, sizeof(params), nil, NULL, 0, frame);
            settings[14] = 1.0f;
        }
        pass(cb, b.dimensionFog, dst, @[copy, depth, noise, copy, fog], settings, sizeof(settings), nil, look, sizeof(look), frame);
        NSArray *keep = @[b, b.dimensionFog, dst, depth, copy, noise, fog];
        [cb addCompletedHandler:^(id<MTLCommandBuffer> completed) { (void)completed; (void)[keep count]; }];
        return 1;
    }
}
typedef struct {
    float reference[4];
    float config[4];
    float dt;
} HZExposure;

static void meterExposure(MCRMetalBloom *b, id<MTLCommandBuffer> cb, id<MTLTexture> source,
                          const float *look, size_t lookLength) {
    // The histogram initializes 64 bins cooperatively. Use complete threadgroups
    // even for small/odd image sizes; the kernel guards the sampled coordinates.
    id<MTLComputeCommandEncoder> meter = [cb computeCommandEncoder];
    meter.label = @"mcopt shade histogram";
    [meter setComputePipelineState:b.histogram];
    [meter setTexture:source atIndex:0];
    [meter setBuffer:b.gpu offset:0 atIndex:18];
    NSUInteger gridWidth = (source.width + 1) / 2;
    NSUInteger gridHeight = (source.height + 1) / 2;
    [meter dispatchThreadgroups:MTLSizeMake((gridWidth + 15) / 16, (gridHeight + 15) / 16, 1)
          threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [meter endEncoding];

    id<MTLComputeCommandEncoder> adapt = [cb computeCommandEncoder];
    adapt.label = @"mcopt shade exposure";
    [adapt setComputePipelineState:b.exposure];
    [adapt setBytes:look length:lookLength atIndex:17];
    [adapt setBuffer:b.gpu offset:0 atIndex:18];
    [adapt dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [adapt endEncoding];
}

int hz_bloom_encode(void *p, void *command, void *source, void *target, float strength, unsigned linearInput, unsigned outputEncoding, const float *tone,
                    unsigned applyCurve, const HZExposure *exposure) {
    @autoreleasepool {
        MCRMetalBloom *b=(__bridge MCRMetalBloom *)p;
        id<MTLCommandBuffer> cb=(__bridge id<MTLCommandBuffer>)command;
        id<MTLTexture> src=(__bridge id<MTLTexture>)source, dst=(__bridge id<MTLTexture>)target;
        if (!cb) return 0;
        if (dst.pixelFormat != b.format) dst=[dst newTextureViewWithPixelFormat:b.format];
        if (!dst) return 0;
        BOOL scaled = src.width != dst.width || src.height != dst.height;
        if (!prepareScene(b,src)) return 0;
        static dispatch_once_t report;
        if (scaled) dispatch_once(&report, ^{
            fprintf(stderr, "Metal finish %lux%lu, presentation %lux%lu\n",
                (unsigned long)b.width, (unsigned long)b.height,
                (unsigned long)dst.width, (unsigned long)dst.height);
        });
        float shift = fmaxf(0.0f, log2f(1964.0f / fmaxf((float)b.height, 1.0f)));
        NSUInteger count = (NSUInteger)MAX(4, 7 - lroundf(shift));
        float weights[7], sum = 0.0f;
        for (NSUInteger i=0;i<count;i++) { weights[i] = powf((float)i + 1.0f + shift, 0.6f); sum += weights[i]; }
        // 0.6 is the original default look's octave spectrum. The bridge's
        // strength is a direct bloom mix; use the source renderer's subtle
        // warm fringe at its default magnitude.
        struct {
            float strength;
            unsigned linearInput, outputEncoding;
            float nearWeight, halation, peak;
            unsigned tone, grade, expose;
            float hdrSceneBrightness;
            unsigned scaled;
        } params = { tone ? tone[4] : strength, linearInput, outputEncoding, weights[0] / sum, 0.04f,
                     tone ? tone[0] : 1.0f, applyCurve && tone, tone != NULL, exposure != NULL, tone ? tone[10] : 1.0f, scaled ? 1u : 0u };
        float look[HZLookBytes/4]; fillLook(look,tone ? tone : (float[14]){[0]=1.0f, [1]=1.0f, [2]=1.0f, [11]=0.20f});
        if (exposure) {
            memcpy(look + 1008 / 4, exposure->reference, sizeof(exposure->reference));
            memcpy(look + 736 / 4, exposure->config, sizeof(exposure->config));
            look[784 / 4] = exposure->dt;
        }
        pass(cb,b.decode,b.linear,@[src],&params,sizeof(params),b.gpu,NULL,0,NULL);
        float downParams[4]={1,1,0,0};
        pass(cb,b.down0,b.levels[0],@[b.linear],downParams,sizeof(downParams),b.gpu,NULL,0,NULL);
        for(NSUInteger i=1;i<count;i++) pass(cb,b.down,b.levels[i],@[b.levels[i-1]],NULL,0,nil,NULL,0,NULL);
        for(NSInteger i=(NSInteger)count-1;i>=1;i--) {
            float upWeights[4]={weights[i]/sum,i==(NSInteger)count-1?0:1,(float)i,tone ? tone[13] : 0.0f};
            id<MTLTexture> coarse=i==(NSInteger)count-1?b.levels[i]:b.ups[i+1];
            pass(cb,b.up,b.ups[i],@[b.levels[i],coarse],upWeights,sizeof(upWeights),nil,NULL,0,NULL);
        }
        // After down0, the linear allocation is free to hold the finished
        // scene. Only the final enlargement touches the Retina-sized target.
        pass(cb,scaled ? b.composeHalf : b.compose,scaled ? b.linear : dst,@[src,b.ups[1],b.levels[0]],&params,sizeof(params),b.gpu,look,sizeof(look),NULL);
        if (scaled) pass(cb,b.enlarge,dst,@[b.linear],NULL,0,nil,NULL,0,NULL);
        if (exposure) meterExposure(b, cb, b.levels[2], look, sizeof(look));
        // HAL uses unretained resources. Keep the current resize generation until GPU completion.
        NSArray *keep = @[b,b.linear,b.levels,b.ups,b.decode,b.down0,b.down,b.up,b.compose,b.composeHalf,b.enlarge,b.histogram,b.exposure,b.gpu,src,dst];
        [cb addCompletedHandler:^(id<MTLCommandBuffer> completed) { (void)completed; (void)[keep count]; }];
        return 1;
    }
}
