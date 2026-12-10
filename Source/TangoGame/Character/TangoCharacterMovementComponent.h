// Copyright Epic Games, Inc. All Rights Reserved.

#pragma once

#include "CoreMinimal.h"
#include "GameFramework/CharacterMovementComponent.h"
#include "TangoCharacterMovementComponent.generated.h"

/**
 * Engine CharacterMovementComponent plus bookkeeping of server corrections on the owning client
 * and of network updates on simulated proxies.
 * Movement behaviour is unchanged; the counters feed TangoMoveDebugSubsystem (TestMoveSync.ps1).
 */
UCLASS()
class TANGOGAME_API UTangoCharacterMovementComponent : public UCharacterMovementComponent
{
	GENERATED_BODY()

public:
	/** Server corrections received since this component was created. Owning client only. */
	int32 GetCorrectionCount() const { return CorrectionCount; }

	/** Distance (cm) the latest correction moved the character. 0 before the first correction. */
	float GetLastCorrectionDistance() const { return LastCorrectionDistance; }

	/** Network position updates received while this character is a simulated proxy. */
	int32 GetSimulatedUpdateCount() const { return SimulatedUpdateCount; }

	virtual void SmoothCorrection(const FVector& OldLocation, const FQuat& OldRotation, const FVector& NewLocation, const FQuat& NewRotation) override;

protected:
	virtual void OnClientCorrectionReceived(FNetworkPredictionData_Client_Character& ClientData, float TimeStamp,
		FVector NewLocation, FVector NewVelocity, FMovementBaseInterfaceData* NewMovementBaseInterfaceData,
		FName NewBaseBoneName, bool bHasBase, bool bBaseRelativePosition, uint8 ServerMovementMode,
		FVector ServerGravityDirection) override;

private:
	int32 CorrectionCount = 0;
	float LastCorrectionDistance = 0.f;
	int32 SimulatedUpdateCount = 0;
};
