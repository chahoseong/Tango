// Copyright Epic Games, Inc. All Rights Reserved.

using UnrealBuildTool;

/// <summary>
/// Automated tests for the Tango module (CQTest).
/// UncookedOnly: built for the editor only and never packaged, so the Developer-only CQTest module
/// can never leak into the Game or Server targets.
/// </summary>
public class TangoTests : ModuleRules
{
	public TangoTests(ReadOnlyTargetRules Target) : base(Target)
	{
		PCHUsage = PCHUsageMode.UseExplicitOrSharedPCHs;

		PrivateDependencyModuleNames.AddRange([
			"Core",
			"CoreUObject",
			"Engine",
			"CQTest",
			"TangoGame"
		]);
	}
}
