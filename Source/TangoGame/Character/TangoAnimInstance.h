// Copyright Epic Games, Inc. All Rights Reserved.

#pragma once

#include "CoreMinimal.h"
#include "Animation/AnimInstance.h"
#include "TangoAnimInstance.generated.h"

/**
 * Feeds the locomotion BlendSpace and the Aim Offset of ABP_TangoCharacter.
 *
 * Two-phase update (Lyra pattern):
 *  - NativeUpdateAnimation (game thread) only COPIES what it needs from the pawn into GameThreadData.
 *  - NativeThreadSafeUpdateAnimation (worker thread) computes the graph inputs from that copy only.
 * To add an input later (e.g. acceleration for Start/Stop states): copy one more field, compute one more value.
 */
UCLASS()
class TANGOGAME_API UTangoAnimInstance : public UAnimInstance
{
	GENERATED_BODY()

public:
	/** Debug/measurement access (TangoAimDebug). Valid on the game thread between animation updates. */
	float GetReceivedAimPitch() const { return ReceivedAimPitch; }
	float GetDisplayedAimPitch() const { return AimPitch; }
	/** Interp speed used by the last update: the asset value or the tango.Aim.ProxyInterpSpeed override. */
	float GetEffectiveProxyAimInterpSpeed() const { return GameThreadData.ProxyAimInterpSpeed; }

protected:
	virtual void NativeUpdateAnimation(float DeltaSeconds) override;
	virtual void NativeThreadSafeUpdateAnimation(float DeltaSeconds) override;

	/** Horizontal speed (cm/s). BlendSpace vertical axis. */
	UPROPERTY(BlueprintReadOnly, Category = "Locomotion")
	float GroundSpeed = 0.f;

	/** Velocity direction relative to the body, [-180, 180]. 0 = forward, 90 = right. BlendSpace horizontal axis. */
	UPROPERTY(BlueprintReadOnly, Category = "Locomotion")
	float Direction = 0.f;

	/** Aim pitch in [-90, 90]. On simulated proxies this is the smoothed value. */
	UPROPERTY(BlueprintReadOnly, Category = "Aim")
	float AimPitch = 0.f;

	/** Aim yaw relative to the body. ~0 while the body strafes with the controller; kept for turn-in-place later. */
	UPROPERTY(BlueprintReadOnly, Category = "Aim")
	float AimYaw = 0.f;

	/** Latest replicated pitch before smoothing (= AimPitch on the owning client and the server). For debugging. */
	UPROPERTY(BlueprintReadOnly, Category = "Aim")
	float ReceivedAimPitch = 0.f;

	/** How fast a simulated proxy's displayed pitch follows the replicated pitch. <= 0 disables smoothing. */
	UPROPERTY(EditDefaultsOnly, Category = "Aim")
	float ProxyAimInterpSpeed = 15.f;

private:
	/** Copied on the game thread; the only pawn data the worker thread may read. */
	struct FGameThreadData
	{
		bool bHasPawn = false;
		FVector Velocity = FVector::ZeroVector;
		FRotator ActorRotation = FRotator::ZeroRotator;
		FRotator BaseAimRotation = FRotator::ZeroRotator;
		ENetRole LocalRole = ROLE_None;
		float ProxyAimInterpSpeed = 0.f; // asset value, or the tango.Aim.ProxyInterpSpeed override
	};
	FGameThreadData GameThreadData;
};
