// Metal-level check of the BC fallback's upload: a BC1 block transcoded to ASTC 4x4 and a BC5_UNORM block transcoded
// to ASTC 4x4 LA (sampled through the (R,A,0,1) descriptor swizzle) are uploaded exactly as runtime/nvn/metal/metal.m
// does, sampled by a shader and read back. Runs on any Metal device (macOS, where BC itself is also available).
#import <Metal/Metal.h>
#include <stdio.h>
#include <string.h>

#define BCF_IMPLEMENTATION
#include "../runtime/nvn/metal/bc_fallback.h"

static int failures;
#define CHECK(cond, ...) do { if (!(cond)) { failures++; fprintf(stderr, "FAIL: " __VA_ARGS__); fputc('\n', stderr); } } while (0)

static const char *msl =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct V { float4 pos [[position]]; float2 uv; };\n"
    "vertex V vs(uint vid [[vertex_id]]) {\n"
    "  float2 p = float2((vid << 1) & 2, vid & 2);\n"
    "  V o; o.pos = float4(p * 2.0 - 1.0, 0, 1); o.uv = float2(p.x, 1.0 - p.y); return o; }\n"
    "fragment float4 fs(V in [[stage_in]], texture2d<float> t [[texture(0)]]) {\n"
    "  constexpr sampler s(coord::normalized, filter::nearest);\n"
    "  return t.sample(s, in.uv); }\n";

static id<MTLTexture> make_target(id<MTLDevice> dev, MTLPixelFormat pf, NSUInteger w, NSUInteger h) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:d];
}

// Renders one 4x4 ASTC texture and returns its 4x4 RGBA8 pixels.
static void sample(id<MTLDevice> dev, id<MTLCommandQueue> q, id<MTLTexture> tex, uint8_t out[4 * 4 * 4]) {
    id<MTLTexture> rt = make_target(dev, MTLPixelFormatRGBA8Unorm, 4, 4);
    id<MTLBuffer> rb = [dev newBufferWithLength:4 * 4 * 4 options:MTLResourceStorageModeShared];
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:@(msl) options:nil error:&err];
    CHECK(lib != nil, "MSL: %s", err.localizedDescription.UTF8String);
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"vs"];
    pd.fragmentFunction = [lib newFunctionWithName:@"fs"];
    pd.colorAttachments[0].pixelFormat = rt.pixelFormat;
    id<MTLRenderPipelineState> pipe = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
    CHECK(pipe != nil, "pipeline: %s", err.localizedDescription.UTF8String);
    id<MTLCommandBuffer> cb = [q commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = rt;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    [e setRenderPipelineState:pipe];
    [e setFragmentTexture:tex atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    [b copyFromTexture:rt sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
            sourceSize:MTLSizeMake(4, 4, 1) toBuffer:rb destinationOffset:0 destinationBytesPerRow:16
      destinationBytesPerImage:64];
    [b endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    memcpy(out, rb.contents, 64);
}

static id<MTLTexture> astc_texture(id<MTLDevice> dev, const uint8_t blocks[16], bool la, bool swizzle_on_view) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatASTC_4x4_LDR
                                                                                width:4 height:4 mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModePrivate;
    if (la && !swizzle_on_view) d.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleAlpha,
                                                                          MTLTextureSwizzleZero, MTLTextureSwizzleOne);
    id<MTLTexture> tex = [dev newTextureWithDescriptor:d];
    id<MTLBuffer> buf = [dev newBufferWithBytes:blocks length:16 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    [b copyFromBuffer:buf sourceOffset:0 sourceBytesPerRow:16 sourceBytesPerImage:16
            sourceSize:MTLSizeMake(4, 4, 1) toTexture:tex destinationSlice:0 destinationLevel:0
      destinationOrigin:MTLOriginMake(0, 0, 0)];
    [b endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (la && swizzle_on_view)  // what apply_swizzle does when the game's BC5 view carries a swizzle
        return [tex newTextureViewWithPixelFormat:tex.pixelFormat textureType:tex.textureType
                                           levels:NSMakeRange(0, tex.mipmapLevelCount)
                                           slices:NSMakeRange(0, 1)
                                          swizzle:MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleAlpha,
                                                                                MTLTextureSwizzleZero, MTLTextureSwizzleOne)];
    return tex;
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) { fprintf(stderr, "no Metal device\n"); return 1; }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        uint8_t bc1[8] = {0x00, 0xF8, 0x1F, 0x00, 0, 0, 0, 0};  // red, blue endpoints, indices 0 -> red
        uint8_t astc[16];
        bcf_decode(0x41, BCF_ASTC_RGBA, bc1, 1, 1, astc);
        uint8_t px[64];
        sample(dev, q, astc_texture(dev, astc, false, false), px);
        printf("BC1 -> ASTC: %u %u %u %u\n", px[0], px[1], px[2], px[3]);
        CHECK(px[0] > 200 && px[1] < 40 && px[2] < 40 && px[3] > 250, "BC1 red/opaque");
        for (int i = 4; i < 64; i += 4)
            CHECK(px[i] == px[0] && px[i + 3] == px[3], "BC1 texel %d differs from the first", i / 4);

        uint8_t bc5[16] = {200, 0, 0, 0, 0, 0, 0, 0, 100, 0, 0, 0, 0, 0, 0, 0};  // R = 200, G = 100
        bcf_decode(0x4B, BCF_ASTC_LA, bc5, 1, 1, astc);
        sample(dev, q, astc_texture(dev, astc, true, false), px);
        printf("BC5 -> ASTC LA (descriptor swizzle): %u %u %u %u\n", px[0], px[1], px[2], px[3]);
        CHECK(px[0] > 195 && px[1] > 95 && px[1] < 105 && px[2] == 0 && px[3] == 255,
              "BC5 (R,G) sampled as (R,G,0,1) through the descriptor");
        sample(dev, q, astc_texture(dev, astc, true, true), px);
        printf("BC5 -> ASTC LA (view swizzle): %u %u %u %u\n", px[0], px[1], px[2], px[3]);
        CHECK(px[0] > 195 && px[1] > 95 && px[1] < 105 && px[2] == 0 && px[3] == 255,
              "BC5 (R,G) sampled as (R,G,0,1) through a texture view");
        CHECK(dev.supportsBCTextureCompression == NO || dev.supportsBCTextureCompression == YES, "BC capability readable");
        printf("metal bc upload: %s (%s, BC %s)\n", failures ? "FAILED" : "OK", dev.name.UTF8String,
               dev.supportsBCTextureCompression ? "native" : "fallback");
    }
    return failures ? 1 : 0;
}
