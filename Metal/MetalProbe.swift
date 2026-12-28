import Foundation
import Metal

struct MetalReport: Encodable, Sendable {
    let name: String
    let maxBufferLengthBytes: Int
    let recommendedMaxWorkingSetSizeBytes: UInt64
    let currentAllocatedSizeBytes: Int
    let hasUnifiedMemory: Bool
    let supportsApple8: Bool
    let maxTexture2DWidth: Int?
    let maxTexture2DHeight: Int?
    let textureLimitSource: String
    let widthAllocationSucceeded: Bool?
    let heightAllocationSucceeded: Bool?
    let supports32BitFloatFiltering: Bool
    let readWriteTextureTier: UInt
    let float32Compute: String
    let canCreateCommandQueue: Bool
    let canCreateComputeEncoder: Bool
    let maxThreadgroupMemoryLengthBytes: Int
    let maxThreadsPerThreadgroupXYZ: [Int]
    let textures: [TextureCheck]

    struct TextureCheck: Encodable, Sendable {
        let pixelFormat: String
        let shaderReadWriteUsageAllocated: Bool
        let singleArgumentReadWriteSupportedByTier: Bool
    }

    static func read() -> Self? {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        // Metal has no general maxTextureDimension2D getter. Use the A16 family
        // limit and confirm each axis separately without a 1 GiB square texture.
        let apple8 = device.supportsFamily(.apple8)
        let edge: Int? = apple8 && !device.supportsFamily(.apple9) ? 16_384 : nil
        func allocates(_ format: MTLPixelFormat, _ width: Int, _ height: Int) -> Bool {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: format, width: width, height: height, mipmapped: false
            )
            descriptor.storageMode = .private
            descriptor.usage = [.shaderRead, .shaderWrite]
            return device.makeTexture(descriptor: descriptor) != nil
        }
        let tier = device.readWriteTextureSupport
        let queue = device.makeCommandQueue()
        let commandBuffer = queue?.makeCommandBuffer()
        let compute = commandBuffer?.makeComputeCommandEncoder()
        compute?.endEncoding()
        let threads = device.maxThreadsPerThreadgroup
        let formats: [(String, MTLPixelFormat)] = [
            ("r32Float", .r32Float), ("rg32Float", .rg32Float), ("rgba32Float", .rgba32Float)
        ]
        return Self(
            name: device.name,
            maxBufferLengthBytes: device.maxBufferLength,
            recommendedMaxWorkingSetSizeBytes: device.recommendedMaxWorkingSetSize,
            currentAllocatedSizeBytes: device.currentAllocatedSize,
            hasUnifiedMemory: device.hasUnifiedMemory,
            supportsApple8: apple8,
            maxTexture2DWidth: edge,
            maxTexture2DHeight: edge,
            textureLimitSource: edge == nil ? "unmapped family" : "Apple8 Metal feature table, axes tested with R32Float",
            widthAllocationSucceeded: edge.map { allocates(.r32Float, $0, 1) },
            heightAllocationSucceeded: edge.map { allocates(.r32Float, 1, $0) },
            supports32BitFloatFiltering: device.supports32BitFloatFiltering,
            readWriteTextureTier: UInt(tier.rawValue),
            float32Compute: "Metal supports 32-bit float arithmetic. Encoder creation tested without dispatching a shader.",
            canCreateCommandQueue: queue != nil,
            canCreateComputeEncoder: compute != nil,
            maxThreadgroupMemoryLengthBytes: device.maxThreadgroupMemoryLength,
            maxThreadsPerThreadgroupXYZ: [threads.width, threads.height, threads.depth],
            textures: formats.map { name, format in
                TextureCheck(
                    pixelFormat: name,
                    shaderReadWriteUsageAllocated: allocates(format, 16, 16),
                    singleArgumentReadWriteSupportedByTier:
                        (format == .r32Float && (tier == .tier1 || tier == .tier2))
                        || (format == .rgba32Float && tier == .tier2)
                )
            }
        )
    }
}
