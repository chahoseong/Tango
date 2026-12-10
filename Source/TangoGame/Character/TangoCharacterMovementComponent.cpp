// Copyright Epic Games, Inc. All Rights Reserved.

#include "Character/TangoCharacterMovementComponent.h"

#include "GameFramework/Character.h"

void UTangoCharacterMovementComponent::OnClientCorrectionReceived(FNetworkPredictionData_Client_Character& ClientData,
	float TimeStamp, FVector NewLocation, FVector NewVelocity, FMovementBaseInterfaceData* NewMovementBaseInterfaceData,
	FName NewBaseBoneName, bool bHasBase, bool bBaseRelativePosition, uint8 ServerMovementMode,
	FVector ServerGravityDirection)
{
	// Called before the correction is applied, so the capsule is still at the predicted location.
	// 3D distance, matching the server's own check (AGameNetworkManager::MAXPOSITIONERRORSQUARED).
	++CorrectionCount;
	LastCorrectionDistance = UpdatedComponent ? FVector::Dist(UpdatedComponent->GetComponentLocation(), NewLocation) : 0.f;

	Super::OnClientCorrectionReceived(ClientData, TimeStamp, NewLocation, NewVelocity, NewMovementBaseInterfaceData,
		NewBaseBoneName, bHasBase, bBaseRelativePosition, ServerMovementMode, ServerGravityDirection);
}

void UTangoCharacterMovementComponent::SmoothCorrection(const FVector& OldLocation, const FQuat& OldRotation,
	const FVector& NewLocation, const FQuat& NewRotation)
{
	// On a simulated proxy the engine calls this when a replicated position arrives (ACharacter::PostNetReceiveLocationAndRotation).
	// The actor itself moves every frame (the proxy simulates ahead with the replicated velocity), so counting
	// these calls is how the update interval is measured.
	if (CharacterOwner && CharacterOwner->GetLocalRole() == ROLE_SimulatedProxy)
	{
		++SimulatedUpdateCount;
	}
	Super::SmoothCorrection(OldLocation, OldRotation, NewLocation, NewRotation);
}
