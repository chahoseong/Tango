// Copyright Epic Games, Inc. All Rights Reserved.

#pragma once

#include "CoreMinimal.h"
#include "GameFramework/GameModeBase.h"
#include "TangoGameMode.generated.h"

/**
 * Server-side game rules for Tango.
 *
 * DefaultPawnClass is NOT set here: the playable pawn is BP_TangoCharacter (it holds the mesh/AnimBP/input
 * asset references), so BP_TangoGameMode derives from this class and picks the pawn in its defaults.
 */
UCLASS()
class TANGOGAME_API ATangoGameMode : public AGameModeBase
{
	GENERATED_BODY()
};
