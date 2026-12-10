// Copyright Epic Games, Inc. All Rights Reserved.

#include "Debug/TangoMoveDebugSubsystem.h"

#include "Character/TangoCharacterMath.h"
#include "Character/TangoCharacterMovementComponent.h"
#include "Components/SkeletalMeshComponent.h"
#include "Engine/GameInstance.h"
#include "Engine/NetDriver.h"
#include "Engine/World.h"
#include "EngineUtils.h"
#include "GameFramework/Character.h"
#include "GameFramework/GameNetworkManager.h"
#include "GameFramework/PlayerController.h"
#include "HAL/IConsoleManager.h"
#include "HAL/PlatformTime.h"
#include "Misc/EngineVersion.h"

DEFINE_LOG_CATEGORY_STATIC(LogTangoMove, Log, All);

namespace
{
	struct FMoveSegment
	{
		ETangoMoveRole Role;
		FVector2D MoveInput;
		float YawRate;
		double Seconds;
	};

	// Every move or turn is followed by a stop, so each one yields a settled-error sample.
	// Forward/back and right/left cancel out, and so do the two turns: one cycle ends where it started.
	constexpr double MoveSeconds = 2.5;
	constexpr double StopSeconds = 1.5;
	constexpr double TurnSeconds = 1.5;
	constexpr float TurnRate = 90.f;

	const FMoveSegment Pattern[] =
	{
		{ ETangoMoveRole::Move, FVector2D( 0.0,  1.0),  0.f,      MoveSeconds }, // forward
		{ ETangoMoveRole::Stop, FVector2D( 0.0,  0.0),  0.f,      StopSeconds },
		{ ETangoMoveRole::Move, FVector2D( 1.0,  0.0),  0.f,      MoveSeconds }, // strafe right
		{ ETangoMoveRole::Stop, FVector2D( 0.0,  0.0),  0.f,      StopSeconds },
		{ ETangoMoveRole::Move, FVector2D( 0.0, -1.0),  0.f,      MoveSeconds }, // back
		{ ETangoMoveRole::Stop, FVector2D( 0.0,  0.0),  0.f,      StopSeconds },
		{ ETangoMoveRole::Move, FVector2D(-1.0,  0.0),  0.f,      MoveSeconds }, // strafe left
		{ ETangoMoveRole::Stop, FVector2D( 0.0,  0.0),  0.f,      StopSeconds },
		{ ETangoMoveRole::Turn, FVector2D( 0.0,  0.0),  TurnRate, TurnSeconds }, // turn right in place
		{ ETangoMoveRole::Stop, FVector2D( 0.0,  0.0),  0.f,      StopSeconds },
		{ ETangoMoveRole::Turn, FVector2D( 0.0,  0.0), -TurnRate, TurnSeconds }, // turn back
		{ ETangoMoveRole::Stop, FVector2D( 0.0,  0.0),  0.f,      StopSeconds },
	};
}

FTangoMoveSample UTangoMoveDebugSubsystem::EvaluatePattern(double TimeSeconds)
{
	double Remaining = FMath::Fmod(FMath::Max(TimeSeconds, 0.0), GetPatternDuration());
	for (int32 Index = 0; Index < UE_ARRAY_COUNT(Pattern); ++Index)
	{
		if (Remaining < Pattern[Index].Seconds)
		{
			return FTangoMoveSample{ Pattern[Index].Role, Pattern[Index].MoveInput, Pattern[Index].YawRate, Index };
		}
		Remaining -= Pattern[Index].Seconds;
	}
	// Only reachable through floating-point rounding at the very end of a cycle.
	const int32 Last = UE_ARRAY_COUNT(Pattern) - 1;
	return FTangoMoveSample{ Pattern[Last].Role, Pattern[Last].MoveInput, Pattern[Last].YawRate, Last };
}

const TCHAR* LexToString(ETangoMoveRole Role)
{
	switch (Role)
	{
	case ETangoMoveRole::Move: return TEXT("Move");
	case ETangoMoveRole::Turn: return TEXT("Turn");
	case ETangoMoveRole::Stop: return TEXT("Stop");
	}
	return TEXT("Unknown");
}

double UTangoMoveDebugSubsystem::GetPatternDuration()
{
	double Total = 0.0;
	for (const FMoveSegment& Segment : Pattern)
	{
		Total += Segment.Seconds;
	}
	return Total;
}

bool UTangoMoveDebugSubsystem::ShouldCreateSubsystem(UObject* Outer) const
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
	TAutoConsoleVariable<bool> CVarMovePattern(
		TEXT("tango.Debug.MovePattern"),
		false,
		TEXT("Drive the local player with the scripted movement pattern (UTangoMoveDebugSubsystem::EvaluatePattern)."));

	TAutoConsoleVariable<bool> CVarMoveLog(
		TEXT("tango.Debug.MoveLog"),
		false,
		TEXT("Log the local player and every simulated proxy's displayed transform once per frame (LogTangoMove)."));

	const TCHAR* SmoothingModeName(ENetworkSmoothingMode Mode)
	{
		switch (Mode)
		{
		case ENetworkSmoothingMode::Disabled:    return TEXT("Disabled");
		case ENetworkSmoothingMode::Linear:      return TEXT("Linear");
		case ENetworkSmoothingMode::Exponential: return TEXT("Exponential");
		default:                                 return TEXT("Unknown");
		}
	}
}

void UTangoMoveDebugSubsystem::Initialize(FSubsystemCollectionBase& Collection)
{
	Super::Initialize(Collection);
	// Interval 0 = every frame: the measurement needs per-frame resolution.
	TickerHandle = FTSTicker::GetCoreTicker().AddTicker(FTickerDelegate::CreateUObject(this, &UTangoMoveDebugSubsystem::Tick), 0.f);
}

void UTangoMoveDebugSubsystem::Deinitialize()
{
	FTSTicker::RemoveTicker(TickerHandle);
	Super::Deinitialize();
}

bool UTangoMoveDebugSubsystem::Tick(float DeltaTime)
{
	int32 Segment = -1;
	if (CVarMovePattern.GetValueOnGameThread())
	{
		Segment = DrivePattern(DeltaTime);
	}
	else
	{
		PatternTime = 0.0;
	}

	if (CVarMoveLog.GetValueOnGameThread())
	{
		LogLocal(Segment);
		LogProxies();
	}
	else
	{
		bConditionsLogged = false;
	}
	return true;
}

int32 UTangoMoveDebugSubsystem::DrivePattern(float DeltaTime)
{
	UWorld* World = GetGameInstance()->GetWorld();
	APlayerController* PlayerController = World ? GetGameInstance()->GetFirstLocalPlayerController(World) : nullptr;
	APawn* Pawn = PlayerController ? PlayerController->GetPawn() : nullptr;
	if (!Pawn)
	{
		return -1;
	}

	const FTangoMoveSample Sample = EvaluatePattern(PatternTime);
	PatternTime += DeltaTime;

	// Same path as the IA_Move/IA_Look handlers in ATangoCharacter, so the pattern exercises the real input flow:
	// movement input is consumed by CharacterMovementComponent, the control yaw turns the strafing body.
	FRotator ControlRotation = PlayerController->GetControlRotation();
	Pawn->AddMovementInput(TangoCharacterMath::ComputeMoveDirection(ControlRotation, Sample.MoveInput));
	ControlRotation.Yaw += Sample.YawRate * DeltaTime;
	PlayerController->SetControlRotation(ControlRotation);
	return Sample.Segment;
}

void UTangoMoveDebugSubsystem::LogLocal(int32 Segment) const
{
	const UWorld* World = GetGameInstance()->GetWorld();
	const APlayerController* PlayerController = World ? GetGameInstance()->GetFirstLocalPlayerController(World) : nullptr;
	const ACharacter* Character = PlayerController ? Cast<ACharacter>(PlayerController->GetPawn()) : nullptr;
	if (!Character)
	{
		return;
	}

	const UTangoCharacterMovementComponent* Movement = Cast<UTangoCharacterMovementComponent>(Character->GetCharacterMovement());
	const FVector Location = Character->GetActorLocation();
	// Dt is the world's last tick: speeds must use it, not the gap between log timestamps (which jitters with the frame).
	UE_LOG(LogTangoMove, Log, TEXT("MoveSync Local T=%.4f Dt=%.5f X=%.2f Y=%.2f Z=%.2f Yaw=%.3f Seg=%d Corr=%d CorrDist=%.2f"),
		FPlatformTime::Seconds(), World->GetDeltaSeconds(), Location.X, Location.Y, Location.Z, Character->GetActorRotation().Yaw, Segment,
		Movement ? Movement->GetCorrectionCount() : -1, Movement ? Movement->GetLastCorrectionDistance() : 0.f);
}

void UTangoMoveDebugSubsystem::LogProxies()
{
	const UWorld* World = GetGameInstance()->GetWorld();
	if (!World)
	{
		return;
	}

	const double Now = FPlatformTime::Seconds();
	for (TActorIterator<ACharacter> It(World); It; ++It)
	{
		const ACharacter* Proxy = *It;
		if (Proxy->GetLocalRole() != ROLE_SimulatedProxy || !Proxy->GetMesh())
		{
			continue;
		}
		if (!bConditionsLogged)
		{
			LogConditions(*Proxy);
			bConditionsLogged = true;
		}

		// Network smoothing moves only the mesh, by an offset on top of its base placement (-96 Z, -90 yaw).
		// Removing that base placement gives the actor transform the player actually sees on screen.
		const FTransform BasePlacement(Proxy->GetBaseRotationOffset(), Proxy->GetBaseTranslationOffset());
		const FTransform Displayed = BasePlacement.Inverse() * Proxy->GetMesh()->GetComponentTransform();
		const FVector Location = Displayed.GetLocation();
		const FVector Raw = Proxy->GetActorLocation();
		const UTangoCharacterMovementComponent* Movement = Cast<UTangoCharacterMovementComponent>(Proxy->GetCharacterMovement());
		UE_LOG(LogTangoMove, Log, TEXT("MoveSync Proxy T=%.4f Dt=%.5f X=%.2f Y=%.2f Z=%.2f Yaw=%.3f RawX=%.2f RawY=%.2f RawZ=%.2f Upd=%d"),
			Now, World->GetDeltaSeconds(), Location.X, Location.Y, Location.Z, Displayed.Rotator().Yaw, Raw.X, Raw.Y, Raw.Z,
			Movement ? Movement->GetSimulatedUpdateCount() : -1);
	}
}

void UTangoMoveDebugSubsystem::LogConditions(const ACharacter& Proxy) const
{
	// Values as actually applied in this process, not as written in config: code and Blueprints can override them.
	// Tick rate and position tolerance are read from this client's copy of the shared config (the server loads the same).
	const UCharacterMovementComponent* Movement = Proxy.GetCharacterMovement();
	const UNetDriver* NetDriver = Proxy.GetWorld() ? Proxy.GetWorld()->GetNetDriver() : nullptr;

	// Segments as "role,right,forward,yawRate,seconds" joined by '|'. Changing this format means bumping LogProtocol.
	TArray<FString> Segments;
	for (const FMoveSegment& Segment : Pattern)
	{
		Segments.Add(FString::Printf(TEXT("%s,%g,%g,%g,%g"), LexToString(Segment.Role),
			Segment.MoveInput.X, Segment.MoveInput.Y, Segment.YawRate, Segment.Seconds));
	}

	UE_LOG(LogTangoMove, Log,
		TEXT("MoveSync Conditions Protocol=%d EngineVersion=%s NetServerMaxTickRate=%d NetUpdateFrequency=%.1f MinNetUpdateFrequency=%.1f ")
		TEXT("SmoothingMode=%s SmoothLocationTime=%.3f SmoothRotationTime=%.3f MaxSmoothUpdateDistance=%.1f NoSmoothUpdateDistance=%.1f ")
		TEXT("MaxPositionErrorSquared=%.2f MaxWalkSpeed=%.1f Pattern=%s"),
		LogProtocol, *FEngineVersion::Current().ToString(),
		NetDriver ? NetDriver->GetNetServerMaxTickRate() : -1,
		Proxy.GetNetUpdateFrequency(), Proxy.GetMinNetUpdateFrequency(),
		SmoothingModeName(Movement->NetworkSmoothingMode),
		Movement->NetworkSimulatedSmoothLocationTime, Movement->NetworkSimulatedSmoothRotationTime,
		Movement->NetworkMaxSmoothUpdateDistance, Movement->NetworkNoSmoothUpdateDistance,
		GetDefault<AGameNetworkManager>()->MAXPOSITIONERRORSQUARED, Movement->MaxWalkSpeed, *FString::Join(Segments, TEXT("|")));
}

#else // !DO_ENABLE_NET_TEST

void UTangoMoveDebugSubsystem::Initialize(FSubsystemCollectionBase& Collection) { Super::Initialize(Collection); }
void UTangoMoveDebugSubsystem::Deinitialize() { Super::Deinitialize(); }
bool UTangoMoveDebugSubsystem::Tick(float) { return false; }
int32 UTangoMoveDebugSubsystem::DrivePattern(float) { return -1; }
void UTangoMoveDebugSubsystem::LogLocal(int32) const {}
void UTangoMoveDebugSubsystem::LogProxies() {}
void UTangoMoveDebugSubsystem::LogConditions(const ACharacter&) const {}

#endif // DO_ENABLE_NET_TEST
