#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

@interface MCRMetalClouds : NSObject
@property(nonatomic,strong) id<MTLLibrary> library;
@property(nonatomic,strong) id<MTLComputePipelineState> bakeNoise, bakeWeather, light;
@property(nonatomic,strong) id<MTLRenderPipelineState> march, resolve, dome, shadow, composite;
@property(nonatomic,strong) id<MTLTexture> noise, weather, marchColor, marchDistance, sceneCopy;
@property(nonatomic,strong) id<MTLBuffer> params;
@property(nonatomic,strong) NSArray<id<MTLTexture>> *distance;
@property(nonatomic,strong) id<MTLSamplerState> lutSampler;
@property(nonatomic) MTLPixelFormat compositeFormat;
@property(nonatomic) BOOL linear, baked;
@end
@implementation MCRMetalClouds
@end

static id<MTLComputePipelineState> compute(id<MTLDevice> dev, id<MTLLibrary> lib, NSString *name, NSError **error) {
    id<MTLFunction> function = [lib newFunctionWithName:name];
    return function ? [dev newComputePipelineStateWithFunction:function error:error] : nil;
}

static id<MTLRenderPipelineState> pipeline(id<MTLDevice> dev, id<MTLLibrary> lib, NSString *name,
                                          MTLPixelFormat format, MTLPixelFormat aux,
                                          BOOL blend, BOOL composite, NSError **error) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.label = name;
    d.vertexFunction = [lib newFunctionWithName:@"cloud_vs"];
    MTLFunctionConstantValues *constants = [MTLFunctionConstantValues new];
    d.fragmentFunction = [lib newFunctionWithName:name constantValues:constants error:error];
    if (!d.vertexFunction || !d.fragmentFunction) return nil;
    d.colorAttachments[0].pixelFormat = format;
    if (aux != MTLPixelFormatInvalid) d.colorAttachments[1].pixelFormat = aux;
    if (composite) d.colorAttachments[0].writeMask = MTLColorWriteMaskRed | MTLColorWriteMaskGreen | MTLColorWriteMaskBlue;
    if (blend) {
        d.colorAttachments[0].blendingEnabled = YES;
        d.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
        d.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    }
    return [dev newRenderPipelineStateWithDescriptor:d error:error];
}

static id<MTLTexture> texture(id<MTLDevice> dev, MTLPixelFormat format, NSUInteger w, NSUInteger h,
                              MTLTextureUsage usage, NSString *label) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = usage;
    id<MTLTexture> t = [dev newTextureWithDescriptor:d];
    t.label = label;
    return t;
}

static id<MTLTexture> target(id<MTLDevice> dev, MTLPixelFormat format, NSUInteger w, NSUInteger h, NSString *label) {
    return texture(dev, format, w, h, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead, label);
}

void *hz_clouds_new(void *device, const char *source, char *error, size_t cap) {
    @autoreleasepool {
        MCRMetalClouds *s = [MCRMetalClouds new];
        id<MTLDevice> dev = (__bridge id<MTLDevice>)device;
        NSError *e = nil;
        MTLCompileOptions *options = [MTLCompileOptions new];
        options.languageVersion = MTLLanguageVersion3_0;
        s.library = [dev newLibraryWithSource:[NSString stringWithUTF8String:source] options:options error:&e];
        if (!s.library) goto fail;
        if (!(s.bakeNoise = compute(dev, s.library, @"cloud_bake_noise", &e))) goto fail;
        if (!(s.bakeWeather = compute(dev, s.library, @"cloud_bake_weather", &e))) goto fail;
        if (!(s.light = compute(dev, s.library, @"hz_cloud_light", &e))) goto fail;
        if (!(s.march = pipeline(dev, s.library, @"cloud_march", MTLPixelFormatRGBA16Float, MTLPixelFormatR32Float, NO, NO, &e))) goto fail;
        if (!(s.resolve = pipeline(dev, s.library, @"cloud_resolve_st", MTLPixelFormatRGBA16Float, MTLPixelFormatR16Uint, NO, NO, &e))) goto fail;
        if (!(s.dome = pipeline(dev, s.library, @"cloud_dome", MTLPixelFormatRGBA16Float, MTLPixelFormatInvalid, NO, NO, &e))) goto fail;
        if (!(s.shadow = pipeline(dev, s.library, @"cloud_shadow", MTLPixelFormatR16Float, MTLPixelFormatInvalid, NO, NO, &e))) goto fail;
        {
            MTLTextureDescriptor *n = [MTLTextureDescriptor new];
            n.textureType = MTLTextureType3D;
            n.pixelFormat = MTLPixelFormatRGBA8Unorm;
            n.width = n.height = n.depth = 64;
            n.mipmapLevelCount = 7;
            n.storageMode = MTLStorageModePrivate;
            n.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            s.noise = [dev newTextureWithDescriptor:n];
            s.noise.label = @"mcopt clouds noise";
            MTLTextureDescriptor *w = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                width:512 height:512 mipmapped:YES];
            w.storageMode = MTLStorageModePrivate;
            w.usage = n.usage;
            s.weather = [dev newTextureWithDescriptor:w];
            s.weather.label = @"mcopt clouds weather";
            MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
            sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
            s.lutSampler = [dev newSamplerStateWithDescriptor:sd];
            if (!s.noise || !s.weather || !s.lutSampler) goto fail;
        }
        return (__bridge_retained void *)s;
    fail:
        snprintf(error, cap, "%s", e ? e.localizedDescription.UTF8String : "Could not create Metal cloud resources");
        return NULL;
    }
}

void hz_clouds_free(void *state) {
    @autoreleasepool {
        (void)CFBridgingRelease(state);
    }
}

static BOOL resize(MCRMetalClouds *s, id<MTLDevice> dev, NSUInteger mw, NSUInteger mh, NSUInteger hw, NSUInteger hh) {
    if (s.distance[0].width == hw && s.distance[0].height == hh &&
        s.marchColor.width == mw && s.marchColor.height == mh) return YES;
    id<MTLTexture> marchColor = target(dev, MTLPixelFormatRGBA16Float, mw, mh, @"mcopt clouds march");
    id<MTLTexture> marchDistance = target(dev, MTLPixelFormatR32Float, mw, mh, @"mcopt clouds march distance");
    id<MTLTexture> d0 = target(dev, MTLPixelFormatR16Uint, hw, hh, @"mcopt clouds distance and age A");
    id<MTLTexture> d1 = target(dev, MTLPixelFormatR16Uint, hw, hh, @"mcopt clouds distance and age B");
    if (!marchColor || !marchDistance || !d0 || !d1) return NO;
    s.marchColor = marchColor;
    s.marchDistance = marchDistance;
    s.distance = @[d0, d1];
    return YES;
}

static id<MTLRenderCommandEncoder> begin(id<MTLCommandBuffer> cb, id<MTLTexture> a, id<MTLTexture> b,
                                         MTLLoadAction load) {
    MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
    d.colorAttachments[0].texture = a;
    d.colorAttachments[0].storeAction = MTLStoreActionStore;
    d.colorAttachments[0].loadAction = load;
    d.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
    if (b) {
        d.colorAttachments[1].texture = b;
        d.colorAttachments[1].storeAction = MTLStoreActionStore;
        d.colorAttachments[1].loadAction = load;
        d.colorAttachments[1].clearColor = MTLClearColorMake(4095, 0, 0, 0);
    }
    return [cb renderCommandEncoderWithDescriptor:d];
}

static void draw(id<MTLRenderCommandEncoder> r) {
    [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [r endEncoding];
}

static void pass(id<MTLCommandBuffer> cb, id<MTLRenderPipelineState> pipeline, id<MTLBuffer> params,
                 id<MTLTexture> a, id<MTLTexture> b, NSArray<id<MTLTexture>> *inputs,
                 const float *shade, id<MTLTexture> lut, id<MTLSamplerState> sampler) {
    id<MTLRenderCommandEncoder> r = begin(cb, a, b, MTLLoadActionDontCare);
    r.label = pipeline.label;
    [r setRenderPipelineState:pipeline];
    [r setFragmentBuffer:params offset:0 atIndex:0];
    for (NSUInteger i = 0; i < inputs.count; i++) [r setFragmentTexture:inputs[i] atIndex:i];
    if (shade) {
        [r setFragmentBytes:shade length:1024 atIndex:16];
        [r setFragmentTexture:lut atIndex:17];
        [r setFragmentSamplerState:sampler atIndex:13];
    }
    draw(r);
}

int hz_clouds_prepare(void *state, void *command, void *skyLut, const float *shade, const float *params, size_t paramsSize,
                      void *shadowMap, void *domePrevious, void *domeNext) {
    @autoreleasepool {
        MCRMetalClouds *s = (__bridge MCRMetalClouds *)state;
        id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)command;
        id<MTLDevice> dev = cb.device;
        id<MTLTexture> lut = (__bridge id<MTLTexture>)skyLut;
        id<MTLTexture> shadow = (__bridge id<MTLTexture>)shadowMap;
        id<MTLTexture> previous = (__bridge id<MTLTexture>)domePrevious;
        id<MTLTexture> next = (__bridge id<MTLTexture>)domeNext;
        if (!cb || !lut) return 0;
        id<MTLBuffer> p = [dev newBufferWithBytes:params length:paramsSize options:MTLResourceStorageModeShared];
        if (!p) return 0;
        id<MTLComputeCommandEncoder> compute = [cb computeCommandEncoder];
        if (!compute) return 0;
        compute.label = @"mcopt clouds lighting and noise bakes";
        BOOL bake = !s.baked;
        if (bake) {
            [compute setComputePipelineState:s.bakeNoise];
            [compute setTexture:s.noise atIndex:0];
            [compute dispatchThreads:MTLSizeMake(64, 64, 64) threadsPerThreadgroup:MTLSizeMake(4, 4, 4)];
            [compute setComputePipelineState:s.bakeWeather];
            [compute setTexture:s.weather atIndex:0];
            [compute dispatchThreads:MTLSizeMake(512, 512, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        }
        [compute setComputePipelineState:s.light];
        [compute setBuffer:p offset:0 atIndex:0];
        [compute setBytes:shade length:1024 atIndex:16];
        [compute dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
        [compute endEncoding];
        if (bake) {
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            [blit generateMipmapsForTexture:s.noise];
            [blit generateMipmapsForTexture:s.weather];
            [blit endEncoding];
        }
        NSArray *weather = @[s.weather, s.noise];
        NSMutableArray *resources = [@[s, p, lut] mutableCopy];
        if (shadow) {
            pass(cb, s.shadow, p, shadow, nil, weather, NULL, nil, nil);
            [resources addObject:shadow];
        }
        if (next && previous) {
            pass(cb, s.dome, p, next, nil, @[s.weather, s.noise, previous], shade, lut, s.lutSampler);
            [resources addObjectsFromArray:@[previous, next]];
        }
        s.baked = YES;
        s.params = p;
        [cb addCompletedHandler:^(id<MTLCommandBuffer> completed) {
            (void)completed;
            (void)[resources count];
        }];
        return 1;
    }
}

int hz_clouds_encode(void *state, void *command, void *color, void *worldDepth, void *skyLut,
                     void *previousHistory, void *nextHistory,
                     const float *shade, const float *composite,
                     unsigned width, unsigned height, unsigned reset, unsigned next) {
    @autoreleasepool {
        MCRMetalClouds *s = (__bridge MCRMetalClouds *)state;
        id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)command;
        id<MTLDevice> dev = cb.device;
        id<MTLTexture> scene = (__bridge id<MTLTexture>)color;
        id<MTLTexture> depth = (__bridge id<MTLTexture>)worldDepth;
        id<MTLTexture> lut = (__bridge id<MTLTexture>)skyLut;
        BOOL linear = composite[35] > 0.5;
        if (!cb || !scene || !depth || depth.pixelFormat != MTLPixelFormatDepth32Float ||
            scene.sampleCount != 1 || depth.sampleCount != 1 || scene.framebufferOnly ||
            scene.width < width || scene.height < height || depth.width < width || depth.height < height ||
            !lut || lut.pixelFormat != MTLPixelFormatRGBA16Float || lut.width != 128 || lut.height != 80) {
            NSLog(@"Native Metal cloud inputs invalid: scene %@, depth %@, LUT %@, viewport %ux%u", scene, depth, lut, width, height);
            return 0;
        }
        if (!s.composite || s.compositeFormat != scene.pixelFormat || s.linear != linear) {
            NSError *e = nil;
            NSString *fn = linear ? @"hz_cloud_linear" : @"hz_cloud_gamma";
            id<MTLRenderPipelineState> p = pipeline(dev, s.library, fn, scene.pixelFormat, MTLPixelFormatInvalid, linear, YES, &e);
            if (!p) {
                NSLog(@"Native Metal clouds composite: %@", e);
                return 0;
            }
            s.composite = p;
            s.compositeFormat = scene.pixelFormat;
            s.linear = linear;
        }
        if (!linear && (!s.sceneCopy || s.sceneCopy.pixelFormat != scene.pixelFormat ||
                        s.sceneCopy.width != width || s.sceneCopy.height != height)) {
            s.sceneCopy = texture(dev, scene.pixelFormat, width, height, MTLTextureUsageShaderRead, @"mcopt gamma scene copy");
            if (!s.sceneCopy) return 0;
        }
        id<MTLBuffer> p = s.params;
        if (!p) return 0;
        const float *params = p.contents;
        NSUInteger hw = (NSUInteger)params[32], hh = (NSUInteger)params[33];
        NSUInteger mw = (NSUInteger)params[34], mh = (NSUInteger)params[35];
        id<MTLTexture> prev = (__bridge id<MTLTexture>)previousHistory;
        id<MTLTexture> hist = (__bridge id<MTLTexture>)nextHistory;
        if (prev.width != hw || prev.height != hh || hist.width != hw || hist.height != hh || next > 1) {
            NSLog(@"Native Metal cloud histories invalid: expected %lux%lu, previous %@, next %@", hw, hh, prev, hist);
            return 0;
        }
        reset |= s.distance[0].width != hw || s.distance[0].height != hh ||
                 s.marchColor.width != mw || s.marchColor.height != mh;
        if (!resize(s, dev, mw, mh, hw, hh)) return 0;
        if (!linear) {
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            MTLOrigin origin = MTLOriginMake(0, 0, 0);
            [blit copyFromTexture:scene sourceSlice:0 sourceLevel:0 sourceOrigin:origin
                        sourceSize:MTLSizeMake(width, height, 1) toTexture:s.sceneCopy
                   destinationSlice:0 destinationLevel:0 destinationOrigin:origin];
            [blit endEncoding];
        }
        NSUInteger old = next ^ 1;
        if (reset) [begin(cb, prev, s.distance[old], MTLLoadActionClear) endEncoding];
        NSArray *weather = @[s.weather, s.noise];
        pass(cb, s.march, p, s.marchColor, s.marchDistance, weather, shade, lut, s.lutSampler);
        pass(cb, s.resolve, p, hist, s.distance[next],
             @[s.marchColor, s.marchDistance, prev, s.distance[old]], NULL, nil, nil);
        id<MTLRenderCommandEncoder> r = begin(cb, scene, nil, MTLLoadActionLoad);
        r.label = @"mcopt clouds over sky and terrain";
        [r setViewport:(MTLViewport){0, 0, width, height, 0, 1}];
        [r setRenderPipelineState:s.composite];
        [r setFragmentBytes:composite length:144 atIndex:0];
        [r setFragmentTexture:depth atIndex:0];
        [r setFragmentTexture:hist atIndex:1];
        [r setFragmentTexture:s.distance[next] atIndex:2];
        if (!linear) [r setFragmentTexture:s.sceneCopy atIndex:3];
        draw(r);
        // wgpu's raw command buffers use unretained Metal references. Keep the recorded
        // pipeline and texture generation alive independently of later resizing and activation.
        NSMutableArray *resources = [@[s, p, s.marchColor, s.marchDistance, prev, hist, s.distance,
                                      s.composite, scene, depth, lut] mutableCopy];
        if (!linear) [resources addObject:s.sceneCopy];
        [cb addCompletedHandler:^(id<MTLCommandBuffer> completed) {
            (void)completed;
            (void)[resources count];
        }];
        return 1;
    }
}
