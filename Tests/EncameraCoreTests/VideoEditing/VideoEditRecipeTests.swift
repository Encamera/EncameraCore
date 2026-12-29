//
//  VideoEditRecipeTests.swift
//  EncameraCoreTests
//

import CoreMedia
import XCTest
@testable import EncameraCore

final class VideoEditRecipeTests: XCTestCase {

    private func seconds(_ value: Double) -> CMTime {
        CMTime(seconds: value, preferredTimescale: 600)
    }

    private func range(_ start: Double, _ end: Double) -> CMTimeRange {
        CMTimeRange(start: seconds(start), end: seconds(end))
    }

    private func assertEqual(_ lhs: CGRect?, _ rhs: CGRect, file: StaticString = #filePath, line: UInt = #line) throws {
        let lhs = try XCTUnwrap(lhs, file: file, line: line)
        XCTAssertEqual(lhs.minX, rhs.minX, accuracy: 1e-9, file: file, line: line)
        XCTAssertEqual(lhs.minY, rhs.minY, accuracy: 1e-9, file: file, line: line)
        XCTAssertEqual(lhs.width, rhs.width, accuracy: 1e-9, file: file, line: line)
        XCTAssertEqual(lhs.height, rhs.height, accuracy: 1e-9, file: file, line: line)
    }

    func testDefaultRecipeIsIdentity() {
        XCTAssertTrue(VideoEditRecipe().isIdentity)
        XCTAssertFalse(VideoEditRecipe().needsReencode)
    }

    func testTrimOnlyDoesNotNeedReencode() {
        let recipe = VideoEditRecipe(timeRange: range(1, 2))
        XCTAssertFalse(recipe.needsReencode)
        XCTAssertFalse(recipe.isIdentity)
    }

    func testRotationAloneIsNotIdentityAndDoesNotNeedReencode() {
        let recipe = VideoEditRecipe(quarterTurns: 1)
        XCTAssertFalse(recipe.isIdentity)
        XCTAssertFalse(recipe.needsReencode)
    }

    func testRemoveAudioAloneIsNotIdentityAndDoesNotNeedReencode() {
        let recipe = VideoEditRecipe(removesAudio: true)
        XCTAssertFalse(recipe.isIdentity)
        XCTAssertFalse(recipe.needsReencode)
    }

    func testRotatedClockwiseTurnsCropRect() throws {
        let turned = VideoEditRecipe(cropRect: CGRect(x: 0, y: 0, width: 0.5, height: 1)).rotatedClockwise()
        XCTAssertEqual(turned.quarterTurns, 1)
        try assertEqual(turned.cropRect, CGRect(x: 0, y: 0, width: 1, height: 0.5))

        let offCenter = VideoEditRecipe(cropRect: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)).rotatedClockwise()
        try assertEqual(offCenter.cropRect, CGRect(x: 0.4, y: 0.1, width: 0.4, height: 0.3))
    }

    func testFourRotationsRestoreRecipe() throws {
        let crop = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)
        var recipe = VideoEditRecipe(cropRect: crop)
        for _ in 0..<4 { recipe = recipe.rotatedClockwise() }
        XCTAssertEqual(recipe.quarterTurns, 0)
        try assertEqual(recipe.cropRect, crop)
    }

    func testCropOrBrightnessNeedsReencode() {
        XCTAssertTrue(VideoEditRecipe(cropRect: CGRect(x: 0, y: 0, width: 0.5, height: 1)).needsReencode)
        XCTAssertTrue(VideoEditRecipe(brightness: 0.1).needsReencode)
    }

    func testFullFrameCropIsIdentity() {
        let recipe = VideoEditRecipe(cropRect: CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertTrue(recipe.isIdentity)
        XCTAssertFalse(recipe.needsReencode)
    }

    func testClampKeepsRangeInsideDuration() throws {
        let duration = seconds(10)

        let past = try XCTUnwrap(VideoEditRecipe(timeRange: range(9.9, 14)).clamped(toDuration: duration).timeRange)
        XCTAssertEqual(past.start.seconds, 9.5, accuracy: 0.001)
        XCTAssertEqual(past.end.seconds, 10, accuracy: 0.001)

        let early = try XCTUnwrap(VideoEditRecipe(timeRange: range(-3, 4)).clamped(toDuration: duration).timeRange)
        XCTAssertEqual(early.start.seconds, 0, accuracy: 0.001)
        XCTAssertEqual(early.end.seconds, 4, accuracy: 0.001)

        let short = try XCTUnwrap(VideoEditRecipe(timeRange: range(3, 3.01)).clamped(toDuration: duration).timeRange)
        XCTAssertEqual(short.start.seconds, 3, accuracy: 0.001)
        XCTAssertEqual(short.duration.seconds, 0.5, accuracy: 0.001)
    }

    func testClampDropsRangeCoveringWholeVideo() {
        let recipe = VideoEditRecipe(timeRange: range(0, 10)).clamped(toDuration: seconds(10))
        XCTAssertNil(recipe.timeRange)
        XCTAssertTrue(recipe.isIdentity)
    }

    func testClampKeepsVideoShorterThanMinimumWhole() {
        XCTAssertNil(VideoEditRecipe(timeRange: range(0.1, 0.2)).clamped(toDuration: seconds(0.3)).timeRange)
    }

    func testClampEnforcesMinimumCropSide() throws {
        let narrow = VideoEditRecipe(cropRect: CGRect(x: 0.5, y: 0, width: 0.01, height: 1)).clamped(toDuration: seconds(10))
        try assertEqual(narrow.cropRect, CGRect(x: 0.5, y: 0, width: 0.1, height: 1))

        let atEdge = VideoEditRecipe(cropRect: CGRect(x: 0.99, y: 0.99, width: 0.01, height: 0.01)).clamped(toDuration: seconds(10))
        try assertEqual(atEdge.cropRect, CGRect(x: 0.9, y: 0.9, width: 0.1, height: 0.1))
    }

    func testClampKeepsCropInsideUnitSquare() throws {
        let recipe = VideoEditRecipe(cropRect: CGRect(x: -0.5, y: 0.5, width: 1, height: 2)).clamped(toDuration: seconds(10))
        try assertEqual(recipe.cropRect, CGRect(x: 0, y: 0.5, width: 0.5, height: 0.5))
    }

    func testBrightnessIsClamped() {
        XCTAssertEqual(VideoEditRecipe(brightness: 0.9).clamped(toDuration: seconds(10)).brightness, 0.5)
        XCTAssertEqual(VideoEditRecipe(brightness: -0.9).clamped(toDuration: seconds(10)).brightness, -0.5)
    }
}
