// Copyright Epic Games, Inc. All Rights Reserved.

#pragma once

#include "CoreMinimal.h"
#include "Containers/Ticker.h"
#include "Subsystems/GameInstanceSubsystem.h"
#include "TangoMoveDebugSubsystem.generated.h"

class ACharacter;

/**
 * What a pattern segment does. Logged with the pattern (MoveSync Conditions), so TestMoveSync.ps1 reads each
 * segment's purpose from the game instead of guessing it from the numbers.
 */
enum class ETangoMoveRole : uint8
{
	Move,	// walk with MoveInput, no turning
	Turn,	// turn in place at YawRate
	Stop,	// no input; the measurement reads how far the remote view is off when the segment ends
};

const TCHAR* LexToString(ETangoMoveRole Role);

/** One point of the scripted movement pattern. */
struct FTangoMoveSample
{
	ETangoMoveRole Role = ETangoMoveRole::Stop;

	/** Same convention as IA_Move: X = right, Y = forward, each in [-1, 1]. */
	FVector2D MoveInput = FVector2D::ZeroVector;

	/** Controller yaw change in degrees per second. Positive turns right. */
	float YawRate = 0.f;

	/** Index of the pattern segment the time falls in. Logged so the analysis can tell segments apart. */
	int32 Segment = 0;
};

/**
 * Client-only tools for measuring how a remote player's movement is replicated (Scripts/TestMoveSync.ps1).
 *
 *  tango.Debug.MovePattern 1   Drives the LOCAL player with EvaluatePattern (replaces keyboard and mouse yaw).
 *  tango.Debug.MoveLog 1       Logs once per frame (LogTangoMove), FPlatformTime::Seconds() timestamps:
 *                                MoveSync Conditions Protocol= ... Pattern=           (once, when a remote character is first seen)
 *                                MoveSync Local T= Dt= X= Y= Z= Yaw= Seg= Corr= CorrDist=  (local player, actor = what its owner sees)
 *                                MoveSync Proxy T= Dt= X= Y= Z= Yaw= RawX= RawY= RawZ= Upd=  (each simulated proxy: X..Yaw = smoothed
 *                                                                mesh, i.e. what is on screen; Raw = actor; Upd = updates received)
 *
 * Compiled out in Shipping (DO_ENABLE_NET_TEST), like UTangoAimDebugSubsystem. EvaluatePattern is always available.
 */
UCLASS()
class TANGOGAME_API UTangoMoveDebugSubsystem : public UGameInstanceSubsystem
{
	GENERATED_BODY()

public:
	/** Version of the MoveSync log format. TestMoveSync.ps1 refuses logs with another value. */
	static constexpr int32 LogProtocol = 1;

	static FTangoMoveSample EvaluatePattern(double TimeSeconds);
	static double GetPatternDuration();

	virtual bool ShouldCreateSubsystem(UObject* Outer) const override;
	virtual void Initialize(FSubsystemCollectionBase& Collection) override;
	virtual void Deinitialize() override;

private:
	bool Tick(float DeltaTime);
	/** Returns the segment driven this frame, or -1 when there is no local pawn. */
	int32 DrivePattern(float DeltaTime);
	void LogLocal(int32 Segment) const;
	void LogProxies();
	void LogConditions(const ACharacter& Proxy) const;

	FTSTicker::FDelegateHandle TickerHandle;

	/** Seconds since the pattern started; restarts whenever tango.Debug.MovePattern is turned on. */
	double PatternTime = 0.0;
	bool bConditionsLogged = false;
};
