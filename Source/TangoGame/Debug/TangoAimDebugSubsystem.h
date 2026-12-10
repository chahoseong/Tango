// Copyright Epic Games, Inc. All Rights Reserved.

#pragma once

#include "CoreMinimal.h"
#include "Containers/Ticker.h"
#include "Subsystems/GameInstanceSubsystem.h"
#include "TangoAimDebugSubsystem.generated.h"

/**
 * Client-only tools for measuring how a remote player's aim pitch is replicated (Scripts/TestAimSync.ps1).
 *
 *  tango.Debug.AimSweep <deg/s>  Drives the LOCAL player's aim pitch as a triangle wave between -60 and 60.
 *                                Replaces the mouse so every run sends the same input.
 *  tango.Debug.AimLog 1          Logs once per frame (LogTangoAim), with FPlatformTime::Seconds() timestamps
 *                                that are comparable across processes on the same PC:
 *                                  AimSync Conditions ...                                 (once, when a remote character is first seen)
 *                                  AimSync Sweep T=<s> Pitch=<deg>                        (local player)
 *                                  AimSync Proxy T=<s> Received=<deg> Displayed=<deg>     (each simulated proxy)
 *
 * Compiled out in Shipping (DO_ENABLE_NET_TEST), like UTangoNetStatsSubsystem.
 */
UCLASS()
class UTangoAimDebugSubsystem : public UGameInstanceSubsystem
{
	GENERATED_BODY()

public:
	virtual bool ShouldCreateSubsystem(UObject* Outer) const override;
	virtual void Initialize(FSubsystemCollectionBase& Collection) override;
	virtual void Deinitialize() override;

private:
	bool Tick(float DeltaTime);
	/** Overlay line under the NetStats overlay: first remote character's received vs displayed pitch. */
	void DrawOverlay(class UCanvas* Canvas, class APlayerController* PlayerController);
	void DriveSweep(float DeltaTime, float DegreesPerSecond, bool bLog);
	void LogProxies();

	FTSTicker::FDelegateHandle TickerHandle;
	FDelegateHandle DrawHandle;

	/** Degrees travelled along the triangle wave since the sweep started. */
	double SweepTravel = 0.0;

	/** The conditions line is written once per logging session, when a remote character is first seen. */
	bool bConditionsLogged = false;
};
