import Metal
@testable import PixelStreamViewer
import XCTest

final class StreamShaderTests: XCTestCase {
    private let size = 33
    private let cell = 16
    private var outputSize: Int { size * 4 }

    func testMixedLayersNeverSampleMissingOrStalePixelsAcrossCellEdges() throws {
        // Both layers show the same grey. Their unused cells hold black. The centre cell
        // is video, and the last row and column of the mask cover partial cells.
        let mask: [UInt8] = [0, 0, 0, 0, 255, 0, 0, 0, 0]
        let pixels = try render(mask: mask, exact: { _, _, video in video ? 0 : 192 },
                                luma: { _, _, video in video ? 192 : 0 })
        XCTAssertTrue(pixels.enumerated().allSatisfy { $0.offset % 4 == 3 || abs(Int($0.element) - 192) <= 3 },
                      "One layer's hidden pixels must not darken the other layer.")
    }

    func testNeutralVideoAndExactPixelsHaveTheSameBlackGreyAndWhiteLevels() throws {
        for level: UInt8 in [0, 16, 49, 128, 235, 255] {
            let pixels = try render(mask: [0, 0, 0, 0, 255, 0, 0, 0, 0],
                                    exact: { _, _, _ in level }, luma: { _, _, _ in level })
            XCTAssertTrue(pixels.enumerated().allSatisfy { $0.offset % 4 == 3 || $0.element == level }, "Neutral level \(level) changed between layers")
        }
    }

    func testFullRangeRec709PrimaryColoursReachTheMetalTarget() throws {
        // Full-range (Y, Cb, Cr) values for red, green and blue.
        let swatches: [(UInt8, UInt8, UInt8, [UInt8])] = [
            (54, 99, 255, [0, 0, 255]), (182, 30, 12, [0, 255, 0]), (18, 255, 116, [255, 0, 0])
        ]
        for (y, cb, cr, expectedBGR) in swatches {
            let pixels = try render(mask: Array(repeating: 255, count: 9),
                                    exact: { _, _, _ in 0 }, luma: { _, _, _ in y }, cb: cb, cr: cr)
            for channel in 0..<3 {
                XCTAssertEqual(Int(pixels[channel]), Int(expectedBGR[channel]), accuracy: 2)
            }
        }
    }

    func testExactNeighboursStillFilterAcrossACellEdge() throws {
        let mask: [UInt8] = [0, 0, 0, 0, 255, 0, 0, 0, 0]
        let pixels = try render(mask: mask, exact: { x, _, _ in x < 16 ? 64 : 192 },
                                luma: { _, _, _ in 192 })
        let firstRow = stride(from: 0, to: outputSize * 4, by: 4).map { pixels[$0] }
        XCTAssertGreaterThan(firstRow[63], 64)
        XCTAssertLessThan(firstRow[64], 192)
    }

    private func render(mask: [UInt8], exact: (Int, Int, Bool) -> UInt8,
                        luma: (Int, Int, Bool) -> UInt8, cb: UInt8 = 128, cr: UInt8 = 128) throws -> [UInt8] {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal is unavailable.") }
        let library = try device.makeLibrary(source: streamShader, options: nil)
        let pipelineDescriptor = MTLRenderPipelineDescriptor()
        pipelineDescriptor.vertexFunction = library.makeFunction(name: "vertexMain")
        pipelineDescriptor.fragmentFunction = library.makeFunction(name: "fragmentMain")
        pipelineDescriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        let pipeline = try device.makeRenderPipelineState(descriptor: pipelineDescriptor)
        func texture(_ width: Int, _ height: Int, _ format: MTLPixelFormat, usage: MTLTextureUsage = .shaderRead) throws -> MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
            descriptor.usage = usage
            descriptor.storageMode = .shared
            return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        }
        func fill(_ texture: MTLTexture, _ values: [UInt8], channels: Int = 1) {
            values.withUnsafeBytes {
                texture.replace(region: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0,
                                withBytes: $0.baseAddress!, bytesPerRow: texture.width * channels)
            }
        }
        let exactTexture = try texture(size, size, .bgra8Unorm)
        let maskTexture = try texture(3, 3, .r8Unorm)
        let lumaTexture = try texture(size, size, .r8Unorm)
        let chromaTexture = try texture(size, size, .rg8Unorm)
        let output = try texture(outputSize, outputSize, .bgra8Unorm, usage: .renderTarget)
        var exactBytes: [UInt8] = [], lumaBytes: [UInt8] = []
        for y in 0..<size {
            for x in 0..<size {
                let video = mask[(y / cell) * 3 + x / cell] != 0
                let grey = exact(x, y, video)
                exactBytes += [grey, grey, grey, 255]
                lumaBytes.append(luma(x, y, video))
            }
        }
        fill(exactTexture, exactBytes, channels: 4)
        fill(maskTexture, mask)
        fill(lumaTexture, lumaBytes)
        fill(chromaTexture, (0..<(size * size * 2)).map { $0.isMultiple(of: 2) ? cb : cr }, channels: 2)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let encoder = try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: pass))
        encoder.setRenderPipelineState(pipeline)
        let maskScale = Float(size) / Float(3 * cell)
        let uniforms: [Float] = [-1, -1, 2, 2, maskScale, maskScale, 1, 1]
        uniforms.withUnsafeBytes {
            encoder.setVertexBytes($0.baseAddress!, length: $0.count, index: 0)
            encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 0)
        }
        for (index, texture) in [exactTexture, maskTexture, lumaTexture, chromaTexture].enumerated() {
            encoder.setFragmentTexture(texture, index: index)
        }
        let sampler = MTLSamplerDescriptor()
        sampler.minFilter = .linear
        sampler.magFilter = .linear
        encoder.setFragmentSamplerState(try XCTUnwrap(device.makeSamplerState(descriptor: sampler)), index: 0)
        sampler.minFilter = .nearest
        sampler.magFilter = .nearest
        encoder.setFragmentSamplerState(try XCTUnwrap(device.makeSamplerState(descriptor: sampler)), index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        XCTAssertEqual(command.status, .completed)
        var pixels = [UInt8](repeating: 0, count: outputSize * outputSize * 4)
        output.getBytes(&pixels, bytesPerRow: outputSize * 4, from: MTLRegionMake2D(0, 0, outputSize, outputSize), mipmapLevel: 0)
        return pixels
    }
}
