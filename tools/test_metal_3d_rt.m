// The Metal API pattern runtime/nvn/metal/renderer.m uses for 3D render targets: a MTLTextureType3D attachment with
// colorAttachments[i].depthPlane selecting the slice (BOTW's 8x8x8 colour LUT, the 32x32x32 noise volume's mips).
// Clears every slice with a distinct colour, reads slice 3 back, and checks it.
#import <Metal/Metal.h>
#include <stdio.h>

int main(void) {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) { fprintf(stderr, "no Metal device\n"); return 1; }
    id<MTLCommandQueue> q = [dev newCommandQueue];
    MTLTextureDescriptor *td = [MTLTextureDescriptor new];
    td.textureType = MTLTextureType3D;
    td.pixelFormat = MTLPixelFormatRGBA8Unorm;
    td.width = 8; td.height = 8; td.depth = 8;
    td.mipmapLevelCount = 1;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    if (!tex) { fprintf(stderr, "3D texture failed\n"); return 1; }
    for (NSUInteger z = 0; z < 8; z++) {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = tex;
        rp.colorAttachments[0].level = 0;
        rp.colorAttachments[0].depthPlane = z;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = MTLClearColorMake((double)z / 8.0, 0.25, 0.5, 1.0);
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
        [e endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.error) { fprintf(stderr, "slice %lu: %s\n", (unsigned long)z, cb.error.localizedDescription.UTF8String); return 1; }
    }
    id<MTLBuffer> buf = [dev newBufferWithLength:8 * 8 * 4 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 3)
               sourceSize:MTLSizeMake(8, 8, 1) toBuffer:buf destinationOffset:0 destinationBytesPerRow:8 * 4
     destinationBytesPerImage:8 * 8 * 4];
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    const uint8_t *p = buf.contents;
    // clearColor 3/8 = 0.375 -> 96 (rounding may be 95/96); green 0.25 -> 64; blue 0.5 -> 128; alpha 255
    if (p[0] < 94 || p[0] > 96 || p[1] != 64 || p[2] != 128 || p[3] != 255) {
        fprintf(stderr, "slice 3 pixel %u %u %u %u\n", p[0], p[1], p[2], p[3]);
        return 1;
    }
    printf("metal_3d_rt: OK (8 slices, depthPlane 3 read back as %u,%u,%u,%u)\n", p[0], p[1], p[2], p[3]);
    return 0;
}
