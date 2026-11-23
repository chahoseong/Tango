// Copyright Epic Games, Inc. All Rights Reserved.

#include "CQTest.h"
#include "Character/TangoCharacterMath.h"

// Run: Scripts/RunUnitTests.ps1 (or Session Frontend > Automation > "Tango").

namespace
{
	constexpr float TangoTestTolerance = 1e-3f;
}

TEST_CLASS(ComputeMoveDirection, "Tango.Character.Math")
{
	TEST_METHOD(Forward_IsSameWhetherLookingLevelDownOrUp)
	{
		const FVector2D Forward(0.f, 1.f);
		const FVector Level = TangoCharacterMath::ComputeMoveDirection(FRotator(0.f, 30.f, 0.f), Forward);
		const FVector Down = TangoCharacterMath::ComputeMoveDirection(FRotator(-80.f, 30.f, 0.f), Forward);
		const FVector Up = TangoCharacterMath::ComputeMoveDirection(FRotator(80.f, 30.f, 0.f), Forward);

		ASSERT_THAT(IsTrue(Level.Equals(Down, TangoTestTolerance), "Looking down must not change the move direction"));
		ASSERT_THAT(IsTrue(Level.Equals(Up, TangoTestTolerance), "Looking up must not change the move direction"));
	}

	TEST_METHOD(Result_StaysInTheHorizontalPlane)
	{
		const FVector Result = TangoCharacterMath::ComputeMoveDirection(FRotator(-60.f, 45.f, 0.f), FVector2D(1.f, 1.f));
		ASSERT_THAT(IsNear(0.0, Result.Z, 1e-3)); // FVector is double precision
	}

	TEST_METHOD(Forward_FollowsControllerYaw)
	{
		const FVector Yaw0 = TangoCharacterMath::ComputeMoveDirection(FRotator(0.f, 0.f, 0.f), FVector2D(0.f, 1.f));
		const FVector Yaw90 = TangoCharacterMath::ComputeMoveDirection(FRotator(0.f, 90.f, 0.f), FVector2D(0.f, 1.f));

		ASSERT_THAT(IsTrue(Yaw0.Equals(FVector::ForwardVector, TangoTestTolerance), "Yaw 0: W moves +X"));
		ASSERT_THAT(IsTrue(Yaw90.Equals(FVector::RightVector, TangoTestTolerance), "Yaw 90: W moves +Y"));
	}

	TEST_METHOD(Right_IsPerpendicularToForward)
	{
		const FVector Right = TangoCharacterMath::ComputeMoveDirection(FRotator(0.f, 0.f, 0.f), FVector2D(1.f, 0.f));
		const FVector Left = TangoCharacterMath::ComputeMoveDirection(FRotator(0.f, 0.f, 0.f), FVector2D(-1.f, 0.f));

		ASSERT_THAT(IsTrue(Right.Equals(FVector::RightVector, TangoTestTolerance), "D moves to the right of the camera"));
		ASSERT_THAT(IsTrue(Left.Equals(-FVector::RightVector, TangoTestTolerance), "A moves to the left of the camera"));
	}

	TEST_METHOD(Diagonal_IsNotNormalized)
	{
		// Contract chosen in [1]: the raw sum is returned (length sqrt(2)); CharacterMovementComponent
		// clamps the input vector to length 1, so diagonals are not faster in game.
		const FVector Diagonal = TangoCharacterMath::ComputeMoveDirection(FRotator(0.f, 0.f, 0.f), FVector2D(1.f, 1.f));
		ASSERT_THAT(IsNear(UE_DOUBLE_SQRT_2, Diagonal.Size(), 1e-3));
	}
};

TEST_CLASS(NormalizeAimPitch, "Tango.Character.Math")
{
	TEST_METHOD(LevelAndSmallUpPitch_AreUnchanged)
	{
		ASSERT_THAT(IsNear(0.f, TangoCharacterMath::NormalizeAimPitch(0.f), TangoTestTolerance));
		ASSERT_THAT(IsNear(10.f, TangoCharacterMath::NormalizeAimPitch(10.f), TangoTestTolerance));
	}

	TEST_METHOD(WrappedDownPitch_BecomesNegative)
	{
		// RemoteViewPitch16 is decompressed into [0, 360): 10 degrees down arrives as 350.
		ASSERT_THAT(IsNear(-10.f, TangoCharacterMath::NormalizeAimPitch(350.f), TangoTestTolerance));
		ASSERT_THAT(IsNear(-90.f, TangoCharacterMath::NormalizeAimPitch(270.f), TangoTestTolerance));
	}

	TEST_METHOD(AlreadySignedPitch_IsUnchanged)
	{
		// The owning client and the server read the controller rotation, which may already be signed.
		ASSERT_THAT(IsNear(-10.f, TangoCharacterMath::NormalizeAimPitch(-10.f), TangoTestTolerance));
	}

	TEST_METHOD(OutOfRange_IsClampedToStraightUpOrDown)
	{
		ASSERT_THAT(IsNear(90.f, TangoCharacterMath::NormalizeAimPitch(100.f), TangoTestTolerance));
		ASSERT_THAT(IsNear(-90.f, TangoCharacterMath::NormalizeAimPitch(260.f), TangoTestTolerance));
	}
};

TEST_CLASS(InterpAimPitch, "Tango.Character.Math")
{
	TEST_METHOD(ZeroDeltaTime_KeepsCurrent)
	{
		ASSERT_THAT(IsNear(10.f, TangoCharacterMath::InterpAimPitch(10.f, 40.f, 0.f, 15.f), TangoTestTolerance));
	}

	TEST_METHOD(OneFrame_MovesTowardTargetWithoutOvershooting)
	{
		const float Up = TangoCharacterMath::InterpAimPitch(0.f, 40.f, 1.f / 60.f, 15.f);
		ASSERT_THAT(IsTrue(Up > 0.f && Up < 40.f, "Moving up: strictly between current and target"));

		const float Down = TangoCharacterMath::InterpAimPitch(0.f, -40.f, 1.f / 60.f, 15.f);
		ASSERT_THAT(IsTrue(Down < 0.f && Down > -40.f, "Moving down: strictly between current and target"));
	}

	TEST_METHOD(HugeStep_StopsExactlyAtTarget)
	{
		// DeltaSeconds * InterpSpeed >= 1 must land on the target, not past it (e.g. a hitch frame).
		ASSERT_THAT(IsNear(40.f, TangoCharacterMath::InterpAimPitch(0.f, 40.f, 1.f, 15.f), TangoTestTolerance));
	}

	TEST_METHOD(RepeatedFrames_ConvergeToTarget)
	{
		float Pitch = -30.f;
		for (int32 Frame = 0; Frame < 60; ++Frame) // one second at 60 fps
		{
			Pitch = TangoCharacterMath::InterpAimPitch(Pitch, 45.f, 1.f / 60.f, 15.f);
		}
		ASSERT_THAT(IsNear(45.f, Pitch, 0.01f));
	}

	TEST_METHOD(NormalizeThenInterp_CrossesTheHorizonTheShortWay)
	{
		// Raw pitch goes 1 -> 359 when the aim dips just below the horizon. Interpolating raw values would
		// swing through 180; normalized it is 1 -> -1, so every intermediate value stays within [-1, 1].
		const float Current = TangoCharacterMath::NormalizeAimPitch(1.f);
		const float Target = TangoCharacterMath::NormalizeAimPitch(359.f);
		const float Next = TangoCharacterMath::InterpAimPitch(Current, Target, 1.f / 60.f, 15.f);
		ASSERT_THAT(IsTrue(Next <= 1.f && Next >= -1.f, "Must not swing the long way around"));
	}
};
