// Copyright Epic Games, Inc. All Rights Reserved.

#include "Character/TangoAnimInstance.h"

#include "Character/TangoCharacterMath.h"
#include "GameFramework/Pawn.h"
#include "HAL/IConsoleManager.h"
#include "KismetAnimationLibrary.h"

#if !UE_BUILD_SHIPPING
namespace
{
	// Lets TestAimSync.ps1 compare smoothing off/on without editing the AnimBP.
	TAutoConsoleVariable<float> CVarProxyAimInterpSpeed(
		TEXT("tango.Aim.ProxyInterpSpeed"),
		-1.f,
		TEXT("Override UTangoAnimInstance::ProxyAimInterpSpeed. <0 = use the asset value, 0 = no smoothing."));
}
#endif

void UTangoAnimInstance::NativeUpdateAnimation(float DeltaSeconds)
{
	Super::NativeUpdateAnimation(DeltaSeconds);

	// Game thread: copy only. No calculations here.
	const APawn* Pawn = TryGetPawnOwner();
	GameThreadData.bHasPawn = Pawn != nullptr;
	if (!Pawn)
	{
		return; // e.g. the AnimBP editor preview
	}

	GameThreadData.Velocity = Pawn->GetVelocity();
	GameThreadData.ActorRotation = Pawn->GetActorRotation();
	// Controller view rotation where a controller exists (owner, server); RemoteViewPitch16 on simulated proxies.
	GameThreadData.BaseAimRotation = Pawn->GetBaseAimRotation();
	GameThreadData.LocalRole = Pawn->GetLocalRole();

	GameThreadData.ProxyAimInterpSpeed = ProxyAimInterpSpeed;
#if !UE_BUILD_SHIPPING
	if (const float Override = CVarProxyAimInterpSpeed.GetValueOnGameThread(); Override >= 0.f)
	{
		GameThreadData.ProxyAimInterpSpeed = Override;
	}
#endif
}

void UTangoAnimInstance::NativeThreadSafeUpdateAnimation(float DeltaSeconds)
{
	Super::NativeThreadSafeUpdateAnimation(DeltaSeconds);

	// Worker thread: read GameThreadData only - never the pawn or other UObjects.
	if (!GameThreadData.bHasPawn)
	{
		return;
	}

	GroundSpeed = GameThreadData.Velocity.Size2D();
	Direction = UKismetAnimationLibrary::CalculateDirection(GameThreadData.Velocity, GameThreadData.ActorRotation);

	// Normalize BEFORE interpolating: raw pitch jumps 1 -> 359 around the horizon, normalized it is 1 -> -1.
	ReceivedAimPitch = TangoCharacterMath::NormalizeAimPitch(GameThreadData.BaseAimRotation.Pitch);

	// Smooth only remote characters. Smoothing the local player's own aim would feel like input lag.
	const float InterpSpeed = GameThreadData.ProxyAimInterpSpeed;
	const bool bSmooth = GameThreadData.LocalRole == ROLE_SimulatedProxy && InterpSpeed > 0.f;
	AimPitch = bSmooth
		? TangoCharacterMath::InterpAimPitch(AimPitch, ReceivedAimPitch, DeltaSeconds, InterpSpeed)
		: ReceivedAimPitch;

	AimYaw = FRotator::NormalizeAxis(GameThreadData.BaseAimRotation.Yaw - GameThreadData.ActorRotation.Yaw);
}
