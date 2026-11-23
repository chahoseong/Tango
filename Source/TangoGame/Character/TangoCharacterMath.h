// Copyright Epic Games, Inc. All Rights Reserved.

#pragma once

#include "CoreMinimal.h"

/**
 * Pure calculations used by ATangoCharacter and UTangoAnimInstance.
 *
 * Rules for this file:
 *  - Inputs in, result out. No UObject access, no globals, no side effects.
 *    (2 and 3 are called from NativeThreadSafeUpdateAnimation on a worker thread.)
 *  - Unit-tested by the TangoTests module (Source/TangoTests/Character/TangoCharacterMathTests.cpp).
 */
namespace TangoCharacterMath
{
	/**
	 * [1] World-space movement for a 2D move input.
	 *
	 * @param ControlRotation  The controller's rotation (camera direction). Its pitch can be anything from
	 *                         looking straight down to straight up.
	 * @param MoveInput        X = right (+D / -A), Y = forward (+W / -S). Each axis is in [-1, 1].
	 * @return                 Direction to pass to AddMovementInput(). Must lie in the horizontal plane (Z = 0),
	 *                         so looking up or down never changes the movement speed.
	 */
	TANGOGAME_API FVector ComputeMoveDirection(const FRotator& ControlRotation, const FVector2D& MoveInput);

	/**
	 * [2] Converts an engine pitch to the Aim Offset's input range.
	 *
	 * @param RawPitch  Pitch from GetBaseAimRotation(). On simulated proxies it is decompressed from
	 *                  RemoteViewPitch16 and comes in [0, 360), so looking 10 degrees down arrives as 350.
	 * @return          Signed pitch in [-90, 90]: positive = looking up, negative = looking down.
	 */
	TANGOGAME_API float NormalizeAimPitch(float RawPitch);

	/**
	 * [3] Moves the displayed pitch one frame toward the replicated pitch (simulated proxies only).
	 *
	 * @param Current       Pitch shown last frame, already normalized to [-90, 90].
	 * @param Target        Latest replicated pitch, already normalized to [-90, 90].
	 * @param DeltaSeconds  Frame time. 0 must leave Current unchanged.
	 * @param InterpSpeed   Larger = follows faster (less smoothing, less delay).
	 * @return              New displayed pitch. Must never overshoot Target.
	 */
	TANGOGAME_API float InterpAimPitch(float Current, float Target, float DeltaSeconds, float InterpSpeed);
}
