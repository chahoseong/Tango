// Copyright Epic Games, Inc. All Rights Reserved.

#pragma once

#include "CoreMinimal.h"
#include "Containers/Ticker.h"
#include "Subsystems/GameInstanceSubsystem.h"
#include "TangoNetStatsSubsystem.generated.h"

class APlayerController;
class UCanvas;

/** Measured quality of the local client's connection to the server. */
struct FTangoMeasuredNetStats
{
	float RttMs = 0.f;
	float JitterMs = 0.f;
	float InLossPercent = 0.f;
	float OutLossPercent = 0.f;
	int32 InPacketsPerSecond = 0;
	int32 OutPacketsPerSecond = 0;
};

/**
 * Client-only debug overlay for network emulation.
 * Shows the packet simulation settings in effect next to the measured RTT / jitter / loss,
 * and logs the same values once per second (LogTangoNet) for TestNetEmulation.ps1.
 * Toggle the overlay with `tango.NetStats 0|1`. Compiled out in Shipping (DO_ENABLE_NET_TEST).
 *
 * `tango.Net.EmulationSchedule <SegmentSeconds> <Profile> <Profile> ...` switches the emulation
 * profile on a fixed timetable within one connection ("Off" turns emulation off), so a test can
 * compare each profile with the Off segments right next to it under the same server and client state.
 * The schedule starts once connected; each logged sample carries the current segment index (Seg=).
 */
UCLASS()
class UTangoNetStatsSubsystem : public UGameInstanceSubsystem
{
	GENERATED_BODY()

public:
	virtual bool ShouldCreateSubsystem(UObject* Outer) const override;
	virtual void Initialize(FSubsystemCollectionBase& Collection) override;
	virtual void Deinitialize() override;

	/** Replaces any running schedule. Segments start once the client is connected. */
	void StartEmulationSchedule(float InSegmentSeconds, const TArray<FString>& InProfiles);

private:
	/** Advances the emulation schedule; applies the next profile when a segment has elapsed. */
	bool TickSchedule(float DeltaTime);

	/** Applies one profile through the engine's NetEmulation console commands. */
	void ApplyEmulationProfile(const FString& Profile) const;

	bool IsConnected() const;

	/** Profiles of the running schedule, one per segment. Empty when no schedule was given. */
	TArray<FString> ScheduleProfiles;
	float ScheduleSegmentSeconds = 0.f;
	/** -1 before the first segment; ScheduleProfiles.Num() once the schedule has finished. */
	int32 ScheduleSegment = INDEX_NONE;
	double SegmentStartSeconds = 0.0;
	FTSTicker::FDelegateHandle ScheduleTickerHandle;

	/** Fills OutStats from the client's connection to the server. Returns false when not connected. */
	bool TryReadMeasuredStats(FTangoMeasuredNetStats& OutStats) const;

	/** One-line description of the packet simulation settings on the client's net driver. */
	FString DescribeEmulationSettings() const;

	void DrawOverlay(UCanvas* Canvas, APlayerController* PlayerController);
	bool LogStats(float DeltaTime);

	FDelegateHandle DrawHandle;
	FTSTicker::FDelegateHandle LogTickerHandle;
};
