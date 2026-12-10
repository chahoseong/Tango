// Copyright Epic Games, Inc. All Rights Reserved.

#include "Debug/TangoAimDebugSubsystem.h"

#include "Character/TangoAnimInstance.h"
#include "Components/SkeletalMeshComponent.h"
#include "Debug/DebugDrawService.h"
#include "Engine/Canvas.h"
#include "Engine/Engine.h"
#include "Engine/GameInstance.h"
#include "Engine/World.h"
#include "EngineUtils.h"
#include "GameFramework/Character.h"
#include "GameFramework/PlayerController.h"
#include "HAL/IConsoleManager.h"
#include "HAL/PlatformTime.h"
#include "Engine/NetDriver.h"
#include "Misc/EngineVersion.h"

DEFINE_LOG_CATEGORY_STATIC(LogTangoAim, Log, All);

bool UTangoAimDebugSubsystem::ShouldCreateSubsystem(UObject* Outer) const
{
#if DO_ENABLE_NET_TEST
	return !IsRunningDedicatedServer();
#else
	return false;
#endif
}

#if DO_ENABLE_NET_TEST

namespace
{
	TAutoConsoleVariable<float> CVarAimSweep(
		TEXT("tango.Debug.AimSweep"),
		0.f,
		TEXT("Degrees per second. > 0 sweeps the local player's aim pitch between -60 and 60 (triangle wave)."));

	TAutoConsoleVariable<bool> CVarAimLog(
		TEXT("tango.Debug.AimLog"),
		false,
		TEXT("Log the sweep and every simulated proxy's received/displayed aim pitch once per frame (LogTangoAim)."));

	constexpr double SweepMinPitch = -60.0;
	constexpr double SweepMaxPitch = 60.0;

	/** Triangle wave: Travel 0 -> Min, rises to Max, falls back to Min, repeats. */
	double TrianglePitch(double Travel)
	{
		const double Span = SweepMaxPitch - SweepMinPitch;
		const double Phase = FMath::Fmod(Travel, 2.0 * Span);
		return Phase < Span ? SweepMinPitch + Phase : SweepMaxPitch - (Phase - Span);
	}
}

void UTangoAimDebugSubsystem::Initialize(FSubsystemCollectionBase& Collection)
{
	Super::Initialize(Collection);
	// Interval 0 = every frame: the measurement needs per-frame resolution.
	TickerHandle = FTSTicker::GetCoreTicker().AddTicker(FTickerDelegate::CreateUObject(this, &UTangoAimDebugSubsystem::Tick), 0.f);
	DrawHandle = UDebugDrawService::Register(TEXT("Game"),
		FDebugDrawDelegate::CreateUObject(this, &UTangoAimDebugSubsystem::DrawOverlay));
}

void UTangoAimDebugSubsystem::Deinitialize()
{
	UDebugDrawService::Unregister(DrawHandle);
	FTSTicker::RemoveTicker(TickerHandle);
	Super::Deinitialize();
}

bool UTangoAimDebugSubsystem::Tick(float DeltaTime)
{
	const float Speed = CVarAimSweep.GetValueOnGameThread();
	const bool bLog = CVarAimLog.GetValueOnGameThread();

	if (Speed > 0.f)
	{
		DriveSweep(DeltaTime, Speed, bLog);
	}
	else
	{
		SweepTravel = 0.0;
	}

	if (bLog)
	{
		LogProxies();
	}
	else
	{
		bConditionsLogged = false;
	}
	return true;
}

void UTangoAimDebugSubsystem::DriveSweep(float DeltaTime, float DegreesPerSecond, bool bLog)
{
	UWorld* World = GetGameInstance()->GetWorld();
	APlayerController* PlayerController = World ? GetGameInstance()->GetFirstLocalPlayerController(World) : nullptr;
	if (!PlayerController || !PlayerController->GetPawn())
	{
		return;
	}

	SweepTravel += static_cast<double>(DeltaTime) * DegreesPerSecond;
	const double Pitch = TrianglePitch(SweepTravel);

	// The control rotation is what CharacterMovementComponent sends to the server with every move;
	// the server then replicates it to other clients as RemoteViewPitch16.
	FRotator ControlRotation = PlayerController->GetControlRotation();
	ControlRotation.Pitch = Pitch;
	PlayerController->SetControlRotation(ControlRotation);

	if (bLog)
	{
		UE_LOG(LogTangoAim, Log, TEXT("AimSync Sweep T=%.4f Pitch=%.3f"), FPlatformTime::Seconds(), Pitch);
	}
}

void UTangoAimDebugSubsystem::LogProxies()
{
	const UWorld* World = GetGameInstance()->GetWorld();
	if (!World)
	{
		return;
	}

	const double Now = FPlatformTime::Seconds();
	for (TActorIterator<ACharacter> It(World); It; ++It)
	{
		if (It->GetLocalRole() != ROLE_SimulatedProxy)
		{
			continue;
		}
		if (const UTangoAnimInstance* Anim = Cast<UTangoAnimInstance>(It->GetMesh()->GetAnimInstance()))
		{
			if (!bConditionsLogged)
			{
				// Values as actually applied in this process (the interp speed includes the CVar override).
				const UNetDriver* NetDriver = World->GetNetDriver();
				UE_LOG(LogTangoAim, Log,
					TEXT("AimSync Conditions EngineVersion=%s NetServerMaxTickRate=%d NetUpdateFrequency=%.1f MinNetUpdateFrequency=%.1f ProxyAimInterpSpeed=%.1f"),
					*FEngineVersion::Current().ToString(), NetDriver ? NetDriver->GetNetServerMaxTickRate() : -1,
					It->GetNetUpdateFrequency(), It->GetMinNetUpdateFrequency(), Anim->GetEffectiveProxyAimInterpSpeed());
				bConditionsLogged = true;
			}
			UE_LOG(LogTangoAim, Log, TEXT("AimSync Proxy T=%.4f Received=%.3f Displayed=%.3f"),
				Now, Anim->GetReceivedAimPitch(), Anim->GetDisplayedAimPitch());
		}
	}
}

void UTangoAimDebugSubsystem::DrawOverlay(UCanvas* Canvas, APlayerController* PlayerController)
{
	const UWorld* World = GetGameInstance()->GetWorld();
	if (!Canvas || !World)
	{
		return;
	}

	for (TActorIterator<ACharacter> It(World); It; ++It)
	{
		if (It->GetLocalRole() != ROLE_SimulatedProxy)
		{
			continue;
		}
		if (const UTangoAnimInstance* Anim = Cast<UTangoAnimInstance>(It->GetMesh()->GetAnimInstance()))
		{
			Canvas->SetDrawColor(FColor::Cyan);
			Canvas->DrawText(GEngine->GetSmallFont(),
				FString::Printf(TEXT("RemoteAim     %s received %.1f | displayed %.1f"),
					*It->GetName(), Anim->GetReceivedAimPitch(), Anim->GetDisplayedAimPitch()),
				20.f, 92.f);
			return; // first remote character only
		}
	}
}

#else // !DO_ENABLE_NET_TEST

void UTangoAimDebugSubsystem::DrawOverlay(UCanvas*, APlayerController*) {}
void UTangoAimDebugSubsystem::Initialize(FSubsystemCollectionBase& Collection) { Super::Initialize(Collection); }
void UTangoAimDebugSubsystem::Deinitialize() { Super::Deinitialize(); }
bool UTangoAimDebugSubsystem::Tick(float) { return false; }
void UTangoAimDebugSubsystem::DriveSweep(float, float, bool) {}
void UTangoAimDebugSubsystem::LogProxies() {}

#endif // DO_ENABLE_NET_TEST
