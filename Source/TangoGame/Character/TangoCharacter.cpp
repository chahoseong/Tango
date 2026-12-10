// Copyright Epic Games, Inc. All Rights Reserved.

#include "Character/TangoCharacter.h"

#include "Camera/CameraComponent.h"
#include "Character/TangoCharacterMath.h"
#include "Character/TangoCharacterMovementComponent.h"
#include "Components/CapsuleComponent.h"
#include "Components/SkeletalMeshComponent.h"
#include "EnhancedInputComponent.h"
#include "EnhancedInputSubsystems.h"
#include "Engine/LocalPlayer.h"
#include "Engine/SkeletalMesh.h"
#include "GameFramework/CharacterMovementComponent.h"
#include "GameFramework/PlayerController.h"
#include "GameFramework/SpringArmComponent.h"
#include "InputActionValue.h"

DEFINE_LOG_CATEGORY_STATIC(LogTangoCharacter, Log, All);

const FName ATangoCharacter::WeaponAttachSocketName(TEXT("weapon_r"));

ATangoCharacter::ATangoCharacter(const FObjectInitializer& ObjectInitializer)
	// ACharacter creates the movement component in its own constructor; this swaps the class it creates.
	: Super(ObjectInitializer.SetDefaultSubobjectClass<UTangoCharacterMovementComponent>(ACharacter::CharacterMovementComponentName))
{
	GetCapsuleComponent()->InitCapsuleSize(42.f, 96.f);

	// Strafe: the body follows the controller yaw immediately; pitch is shown by the Aim Offset instead.
	bUseControllerRotationYaw = true;
	bUseControllerRotationPitch = false;
	bUseControllerRotationRoll = false;

	UCharacterMovementComponent* Movement = GetCharacterMovement();
	Movement->bOrientRotationToMovement = false;
	Movement->bUseControllerDesiredRotation = false;
	// Jog speed. Must equal the top row of BS_MM_Rifle_Locomotion (GroundSpeed axis) or the feet slide.
	Movement->MaxWalkSpeed = 400.f;

	// Mannequin meshes are authored +Y forward and with the origin at the feet.
	GetMesh()->SetRelativeLocationAndRotation(FVector(0.f, 0.f, -96.f), FRotator(0.f, -90.f, 0.f));

	// Over-the-right-shoulder camera. The boom follows the control rotation (yaw and pitch),
	// and pulls in when it would clip into a wall (bDoCollisionTest is on by default).
	CameraBoom = CreateDefaultSubobject<USpringArmComponent>(TEXT("CameraBoom"));
	CameraBoom->SetupAttachment(RootComponent);
	CameraBoom->TargetArmLength = 250.f;
	CameraBoom->SocketOffset = FVector(0.f, 60.f, 60.f);
	CameraBoom->bUsePawnControlRotation = true;

	FollowCamera = CreateDefaultSubobject<UCameraComponent>(TEXT("FollowCamera"));
	FollowCamera->SetupAttachment(CameraBoom, USpringArmComponent::SocketName);
	FollowCamera->bUsePawnControlRotation = false;

	WeaponMesh = CreateDefaultSubobject<USkeletalMeshComponent>(TEXT("WeaponMesh"));
	WeaponMesh->SetupAttachment(GetMesh(), WeaponAttachSocketName);
	WeaponMesh->SetCollisionEnabled(ECollisionEnabled::NoCollision);
}

void ATangoCharacter::PostInitializeComponents()
{
	Super::PostInitializeComponents();

	// Attaching to a missing bone/socket silently falls back to the mesh origin (the rifle ends up at the feet).
	// SKM_*_Simple meshes have no weapon bones; the full SKM_Manny/SKM_Quinn do.
	if (GetMesh()->GetSkeletalMeshAsset() && !GetMesh()->DoesSocketExist(WeaponAttachSocketName))
	{
		UE_LOG(LogTangoCharacter, Warning, TEXT("%s: body mesh %s has no '%s' bone/socket - the weapon will not follow the hand."),
			*GetName(), *GetMesh()->GetSkeletalMeshAsset()->GetName(), *WeaponAttachSocketName.ToString());
	}
}

void ATangoCharacter::NotifyControllerChanged()
{
	Super::NotifyControllerChanged();

	// Only a locally controlled player has a LocalPlayer; on the dedicated server this does nothing.
	if (const APlayerController* PlayerController = Cast<APlayerController>(Controller))
	{
		if (UEnhancedInputLocalPlayerSubsystem* Subsystem =
				ULocalPlayer::GetSubsystem<UEnhancedInputLocalPlayerSubsystem>(PlayerController->GetLocalPlayer()))
		{
			Subsystem->AddMappingContext(DefaultMappingContext, 0);
		}
	}
}

void ATangoCharacter::SetupPlayerInputComponent(UInputComponent* PlayerInputComponent)
{
	Super::SetupPlayerInputComponent(PlayerInputComponent);

	UEnhancedInputComponent* EnhancedInput = CastChecked<UEnhancedInputComponent>(PlayerInputComponent);
	if (!MoveAction || !LookAction)
	{
		UE_LOG(LogTangoCharacter, Error, TEXT("%s: MoveAction/LookAction are not set - assign them in the Blueprint."), *GetName());
		return;
	}

	EnhancedInput->BindAction(MoveAction, ETriggerEvent::Triggered, this, &ThisClass::Move);
	EnhancedInput->BindAction(LookAction, ETriggerEvent::Triggered, this, &ThisClass::Look);
}

void ATangoCharacter::Move(const FInputActionValue& Value)
{
	if (Controller)
	{
		AddMovementInput(TangoCharacterMath::ComputeMoveDirection(Controller->GetControlRotation(), Value.Get<FVector2D>()));
	}
}

void ATangoCharacter::Look(const FInputActionValue& Value)
{
	const FVector2D LookInput = Value.Get<FVector2D>();
	AddControllerYawInput(LookInput.X);
	AddControllerPitchInput(LookInput.Y);
}
