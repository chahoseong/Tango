#include "Character/TangoCharacterMath.h"

namespace TangoCharacterMath
{
	FVector ComputeMoveDirection(const FRotator& ControlRotation, const FVector2D& MoveInput)
	{
		const FRotator YawRotation(0.0f, ControlRotation.Yaw, 0.0f);
		const FVector ForwardDirection = FRotationMatrix(YawRotation).GetUnitAxis(EAxis::X);
		const FVector RightDirection = FRotationMatrix(YawRotation).GetUnitAxis(EAxis::Y);
		
		return ForwardDirection * MoveInput.Y + RightDirection * MoveInput.X;
	}

	float NormalizeAimPitch(float RawPitch)
	{
		return FMath::ClampAngle(RawPitch, -90.0f, 90.0f);
	}

	float InterpAimPitch(float Current, float Target, float DeltaSeconds, float InterpSpeed)
	{
		return FMath::FInterpTo(Current, Target, DeltaSeconds, InterpSpeed);
	}
}
