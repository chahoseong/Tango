// Copyright Epic Games, Inc. All Rights Reserved.

#include "CQTest.h"
#include "Debug/TangoMoveDebugSubsystem.h"

// What TestMoveSync.ps1 needs from the pattern. Each test is one measurement requirement.

namespace
{
	/** Sampling step when walking through one cycle (~ one frame at 120 fps). */
	constexpr double SampleStep = 1.0 / 120.0;

	/** The settled error is read at the end of a stop; the slowest settle measured (Bad, one lost packet) took ~0.75 s. */
	constexpr double MinStopSeconds = 1.0;

	/** Long enough to reach full speed (default acceleration ~0.2 s) and still have a steady stretch. */
	constexpr double MinSteadyRunSeconds = 2.0;

	/** Long enough for the rotation lag search to see a full turn start and end. */
	constexpr double MinTurnSeconds = 1.0;

	bool IsStill(const FTangoMoveSample& Sample)
	{
		return Sample.MoveInput.IsNearlyZero() && FMath::IsNearlyZero(Sample.YawRate);
	}

	bool IsStop(const FTangoMoveSample& Sample)
	{
		return Sample.Role == ETangoMoveRole::Stop;
	}

	/** Longest stretch (seconds) in one cycle where Predicate holds and the sample does not change. */
	template <typename PredicateType>
	double LongestStretch(PredicateType Predicate)
	{
		const double Duration = UTangoMoveDebugSubsystem::GetPatternDuration();
		double Longest = 0.0;
		double Current = 0.0;
		FTangoMoveSample Previous = UTangoMoveDebugSubsystem::EvaluatePattern(0.0);
		for (double T = 0.0; T < Duration; T += SampleStep)
		{
			const FTangoMoveSample Sample = UTangoMoveDebugSubsystem::EvaluatePattern(T);
			const bool bSameAsPrevious = Sample.MoveInput.Equals(Previous.MoveInput) && FMath::IsNearlyEqual(Sample.YawRate, Previous.YawRate);
			Current = (Predicate(Sample) && bSameAsPrevious) ? Current + SampleStep : (Predicate(Sample) ? SampleStep : 0.0);
			Longest = FMath::Max(Longest, Current);
			Previous = Sample;
		}
		return Longest;
	}
}

TEST_CLASS(MovePattern, "Tango.Debug.MovePattern")
{
	TEST_METHOD(Duration_IsPositive)
	{
		ASSERT_THAT(IsTrue(UTangoMoveDebugSubsystem::GetPatternDuration() > 0.0, "A cycle must have a length"));
	}

	TEST_METHOD(Pattern_RepeatsEveryDuration)
	{
		const double Duration = UTangoMoveDebugSubsystem::GetPatternDuration();
		ASSERT_THAT(IsTrue(Duration > 0.0, "A cycle must have a length"));
		// Offset by 0.125 s so no sample sits exactly on a segment boundary, where rounding could pick either side.
		for (double T = 0.125; T < Duration; T += 0.25)
		{
			const FTangoMoveSample First = UTangoMoveDebugSubsystem::EvaluatePattern(T);
			const FTangoMoveSample Second = UTangoMoveDebugSubsystem::EvaluatePattern(T + Duration);
			ASSERT_THAT(IsTrue(First.MoveInput.Equals(Second.MoveInput) && First.Segment == Second.Segment,
				"The pattern must loop so any measurement length works"));
		}
	}

	TEST_METHOD(MoveInput_StaysInStickRange)
	{
		for (double T = 0.0; T < UTangoMoveDebugSubsystem::GetPatternDuration(); T += SampleStep)
		{
			const FVector2D Input = UTangoMoveDebugSubsystem::EvaluatePattern(T).MoveInput;
			ASSERT_THAT(IsTrue(FMath::Abs(Input.X) <= 1.0 && FMath::Abs(Input.Y) <= 1.0, "Input beyond a full stick is clamped by the engine"));
		}
	}

	TEST_METHOD(Role_MatchesWhatTheSegmentDoes)
	{
		// The analysis trusts the role, so a Stop that still moves (or a Move that turns) would be measured as something else.
		for (double T = 0.0; T < UTangoMoveDebugSubsystem::GetPatternDuration(); T += SampleStep)
		{
			const FTangoMoveSample Sample = UTangoMoveDebugSubsystem::EvaluatePattern(T);
			const bool bMoves = !Sample.MoveInput.IsNearlyZero();
			const bool bTurns = !FMath::IsNearlyZero(Sample.YawRate);
			switch (Sample.Role)
			{
			case ETangoMoveRole::Move: ASSERT_THAT(IsTrue(bMoves && !bTurns, "Move must walk without turning")); break;
			case ETangoMoveRole::Turn: ASSERT_THAT(IsTrue(!bMoves && bTurns, "Turn must turn in place")); break;
			case ETangoMoveRole::Stop: ASSERT_THAT(IsTrue(IsStill(Sample), "Stop must have no input")); break;
			}
		}
	}

	TEST_METHOD(HasAStopLongEnoughToSettle)
	{
		ASSERT_THAT(IsTrue(LongestStretch(IsStop) >= MinStopSeconds, "Needs a Stop of at least 1 s to read the settled error"));
	}

	TEST_METHOD(HasASteadyFullSpeedRun)
	{
		const double Longest = LongestStretch([](const FTangoMoveSample& Sample)
		{
			return Sample.MoveInput.Size() >= 0.99 && FMath::IsNearlyZero(Sample.YawRate);
		});
		ASSERT_THAT(IsTrue(Longest >= MinSteadyRunSeconds, "Needs a straight full-speed run of at least 2 s to measure stutter"));
	}

	TEST_METHOD(HasATurnLongEnoughToMeasure)
	{
		const double Longest = LongestStretch([](const FTangoMoveSample& Sample)
		{
			return !FMath::IsNearlyZero(Sample.YawRate);
		});
		ASSERT_THAT(IsTrue(Longest >= MinTurnSeconds, "Needs a steady turn of at least 1 s to measure rotation lag"));
	}

	TEST_METHOD(Cycle_EndsWhereItStarted)
	{
		// Integrate one cycle the way the character would move (input in the controller's yaw frame),
		// ignoring acceleration. Ending far from the start would walk the character off the floor over many cycles.
		const double Duration = UTangoMoveDebugSubsystem::GetPatternDuration();
		double Yaw = 0.0;
		FVector2D Position = FVector2D::ZeroVector; // in "full-stick seconds"; x400 = cm at jog speed
		for (double T = 0.0; T < Duration; T += SampleStep)
		{
			const FTangoMoveSample Sample = UTangoMoveDebugSubsystem::EvaluatePattern(T);
			const double YawRad = FMath::DegreesToRadians(Yaw);
			const FVector2D Forward(FMath::Cos(YawRad), FMath::Sin(YawRad));
			const FVector2D Right(-FMath::Sin(YawRad), FMath::Cos(YawRad));
			Position += (Forward * Sample.MoveInput.Y + Right * Sample.MoveInput.X) * SampleStep;
			Yaw += Sample.YawRate * SampleStep;
		}

		ASSERT_THAT(IsTrue(Position.Size() <= 0.1, "Net displacement per cycle must be ~0 (0.1 = 40 cm at jog speed)"));
		ASSERT_THAT(IsTrue(FMath::Abs(FRotator::NormalizeAxis(Yaw)) <= 1.0, "Net yaw per cycle must be ~0"));
	}
};
