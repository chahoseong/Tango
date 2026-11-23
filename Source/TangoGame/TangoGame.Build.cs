// Copyright Epic Games, Inc. All Rights Reserved.

using UnrealBuildTool;

public class TangoGame : ModuleRules
{
	public TangoGame(ReadOnlyTargetRules Target) : base(Target)
	{
		PCHUsage = PCHUsageMode.UseExplicitOrSharedPCHs;
		
		PublicIncludePaths.AddRange([
			ModuleDirectory
		]);
	
		PublicDependencyModuleNames.AddRange([
			"Core",
			"CoreUObject",
			"Engine",
			"EnhancedInput",
			"GameplayAbilities",
			"GameplayTags",
			"GameplayTasks",
			"NetCore"
		]);

		PrivateDependencyModuleNames.AddRange([
			"AnimGraphRuntime" // UKismetAnimationLibrary::CalculateDirection
		]);
	}
}
