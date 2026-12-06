// MetalFX spatial scaler availability/pattern used by runtime/nvn/metal/metal.m renderer_metalfx_scene: 1600x900
// scene -> 1920x1080 final image. Needs a Mac whose GPU supports MTLFXSpatialScaler (all Apple Silicon).
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#include <stdio.h>

int main(void) {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev || ![MTLFXSpatialScalerDescriptor supportsDevice:dev]) {
        fprintf(stderr, "MetalFX spatial scaler not supported\n");
        return 1;
    }
    id<MTLCommandQueue> q = [dev newCommandQueue];
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                  width:1600 height:900 mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModeShared;
    id<MTLTexture> in = [dev newTextureWithDescriptor:td];
    uint8_t *px = malloc(1600 * 900 * 4);
    for (int i = 0; i < 1600 * 900; i++) { px[i * 4] = 40; px[i * 4 + 1] = 90; px[i * 4 + 2] = 140; px[i * 4 + 3] = 255; }
    [in replaceRegion:MTLRegionMake2D(0, 0, 1600, 900) mipmapLevel:0 withBytes:px bytesPerRow:1600 * 4];
    free(px);
    MTLFXSpatialScalerDescriptor *d = [MTLFXSpatialScalerDescriptor new];
    d.inputWidth = 1600; d.inputHeight = 900; d.outputWidth = 1920; d.outputHeight = 1080;
    d.colorTextureFormat = MTLPixelFormatRGBA8Unorm; d.outputTextureFormat = MTLPixelFormatRGBA8Unorm;
    d.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
    id<MTLFXSpatialScaler> fx = [d newSpatialScalerWithDevice:dev];
    if (!fx) { fprintf(stderr, "scaler creation failed\n"); return 1; }
    MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                  width:1920 height:1080 mipmapped:NO];
    od.usage = fx.outputTextureUsage | MTLTextureUsageShaderRead;
    od.storageMode = MTLStorageModePrivate;
    id<MTLTexture> out = [dev newTextureWithDescriptor:od];
    fx.colorTexture = in; fx.inputContentWidth = 1600; fx.inputContentHeight = 900; fx.outputTexture = out;
    id<MTLCommandBuffer> cb = [q commandBuffer];
    [fx encodeToCommandBuffer:cb];
    id<MTLBuffer> buf = [dev newBufferWithLength:1920 * 1080 * 4 options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:out sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(1920, 1080, 1)
                 toBuffer:buf destinationOffset:0 destinationBytesPerRow:1920 * 4 destinationBytesPerImage:1920 * 1080 * 4];
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.error) { fprintf(stderr, "MetalFX: %s\n", cb.error.localizedDescription.UTF8String); return 1; }
    const uint8_t *p = buf.contents + ((1080 / 2) * 1920 + 960) * 4;
    printf("metalfx_scene: OK (1600x900 -> 1920x1080, centre %u,%u,%u,%u)\n", p[0], p[1], p[2], p[3]);
    return (p[0] > 20 && p[1] > 60 && p[2] > 100) ? 0 : 1;
}
