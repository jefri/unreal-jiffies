#include "JiffiesAnalytics.h"
#include "Dom/JsonValue.h"
#include "Dom/JsonObject.h"
#include "Engine/GameInstance.h"
#include "Engine/World.h"
#include "GeneralProjectSettings.h"
#include "HAL/FileManager.h"
#include "HAL/PlatformMemory.h"
#include "HAL/PlatformMisc.h"
#include "Misc/FileHelper.h"
#include "Misc/Paths.h"
#include "Policies/CondensedJsonPrintPolicy.h"
#include "Scalability.h"
#include "Serialization/JsonSerializer.h"
#include "Serialization/JsonWriter.h"

namespace
{
	constexpr int32 SchemaVersion = 1;

	TSharedRef<FJsonObject> MakeObject(TConstArrayView<FJiffiesField> Fields)
	{
		TSharedRef<FJsonObject> Object = MakeShared<FJsonObject>();
		for (const FJiffiesField& Field : Fields)
		{
			Object->SetField(Field.Name, Field.Value);
		}
		return Object;
	}

	FString Print(const TSharedRef<FJsonObject>& Object)
	{
		FString Out;
		FJsonSerializer::Serialize(Object, TJsonWriterFactory<TCHAR, TCondensedJsonPrintPolicy<TCHAR>>::Create(&Out));
		return Out;
	}

	const TCHAR* PresetName()
	{
		static const TCHAR* const Names[] = { TEXT("low"), TEXT("medium"), TEXT("high"), TEXT("epic"), TEXT("cinematic") };
		const int32 Level = Scalability::GetQualityLevels().GetSingleQualityLevel();
		return Level >= 0 && Level < UE_ARRAY_COUNT(Names) ? Names[Level] : TEXT("custom");
	}
}

FJiffiesField::FJiffiesField(const TCHAR* InName, int32 Number) : Name(InName), Value(MakeShared<FJsonValueNumber>(Number)) {}
FJiffiesField::FJiffiesField(const TCHAR* InName, float Number) : Name(InName), Value(MakeShared<FJsonValueNumber>(FMath::RoundToDouble(Number * 10.0) / 10.0)) {}
FJiffiesField::FJiffiesField(const TCHAR* InName, bool bValue) : Name(InName), Value(MakeShared<FJsonValueBoolean>(bValue)) {}
FJiffiesField::FJiffiesField(const TCHAR* InName, const FString& Text) : Name(InName), Value(MakeShared<FJsonValueString>(Text)) {}

FJiffiesField::FJiffiesField(const TCHAR* InName, const TArray<int32>& Numbers) : Name(InName)
{
	TArray<TSharedPtr<FJsonValue>> Values;
	for (const int32 Number : Numbers)
	{
		Values.Add(MakeShared<FJsonValueNumber>(Number));
	}
	Value = MakeShared<FJsonValueArray>(Values);
}

const TCHAR* JiffiesAnalytics::RunCountBucket(int32 Runs)
{
	return Runs <= 1 ? TEXT("1") : Runs <= 3 ? TEXT("2-3") : Runs <= 10 ? TEXT("4-10") : Runs <= 30 ? TEXT("11-30") : TEXT("31+");
}

const TCHAR* JiffiesAnalytics::TimeBucket(float Seconds)
{
	const float Minutes = Seconds / 60.f;
	return Minutes < 1.f ? TEXT("0-1") : Minutes < 3.f ? TEXT("1-3") : Minutes < 5.f ? TEXT("3-5") : Minutes < 10.f ? TEXT("5-10")
		: Minutes < 15.f ? TEXT("10-15") : Minutes < 30.f ? TEXT("15-30") : Minutes < 45.f ? TEXT("30-45") : Minutes < 60.f ? TEXT("45-60") : TEXT("60+");
}

const TCHAR* JiffiesAnalytics::MemoryBucket(uint32 Gigabytes)
{
	return Gigabytes <= 8 ? TEXT("0-8") : Gigabytes <= 16 ? TEXT("9-16") : Gigabytes <= 32 ? TEXT("17-32") : TEXT("33+");
}

FString JiffiesAnalytics::GetBuild()
{
	return GetDefault<UGeneralProjectSettings>()->ProjectVersion;
}

FString JiffiesAnalytics::ToJson(TConstArrayView<FJiffiesField> Fields)
{
	return Print(MakeObject(Fields));
}

void JiffiesAnalytics::WriteLine(const TCHAR* File, const FString& Json)
{
#if JIFFIES_DEV_LOG
	// Automation can inspect the in-memory events without changing the player's logs.
	if (GIsAutomationTesting || FPaths::GetCleanFilename(File) != File || FString(File).IsEmpty())
	{
		return;
	}
	const FString Directory = FPaths::ProjectSavedDir() / TEXT("Analytics");
	IFileManager::Get().MakeDirectory(*Directory, true);
	const FString Path = Directory / FString::Printf(TEXT("%s-%s.jsonl"), File, *FDateTime::UtcNow().ToString(TEXT("%Y-%m-%d")));
	if (!FFileHelper::SaveStringToFile(Json + TEXT("\n"), *Path, FFileHelper::EEncodingOptions::ForceUTF8WithoutBOM, &IFileManager::Get(), FILEWRITE_Append))
	{
		UE_LOG(LogTemp, Warning, TEXT("Could not append analytics to %s"), *Path);
	}
#endif
}

// ---------------------------------------------------------------------------------------------
// FJiffiesFrameStats

void FJiffiesFrameStats::Add(float Seconds)
{
	if (Counts.IsEmpty())
	{
		Counts.SetNumZeroed(Steps);
	}
	++Counts[FMath::Clamp(FMath::FloorToInt32(Seconds / StepSeconds), 0, Steps - 1)];
	++Frames;
	Hitches += Seconds >= HitchSeconds ? 1 : 0;
}

int32 FJiffiesFrameStats::GetRate(float SlowestShare) const
{
	int32 Left = FMath::Max(1, FMath::CeilToInt32(Frames * SlowestShare));
	for (int32 Step = Counts.Num() - 1; Step >= 0; --Step)
	{
		Left -= Counts[Step];
		if (Left <= 0)
		{
			return FMath::RoundToInt32(1.f / ((Step + 0.5f) * StepSeconds));
		}
	}
	return 0;
}

// ---------------------------------------------------------------------------------------------
// UJiffiesAnalyticsSubsystem

UJiffiesAnalyticsSubsystem* UJiffiesAnalyticsSubsystem::Get(const UObject* WorldContext)
{
	const UWorld* World = WorldContext ? WorldContext->GetWorld() : nullptr;
	const UGameInstance* GameInstance = World ? World->GetGameInstance() : nullptr;
	return GameInstance ? GameInstance->GetSubsystem<UJiffiesAnalyticsSubsystem>() : nullptr;
}

void UJiffiesAnalyticsSubsystem::BeginRun(const TCHAR* Event, TConstArrayView<FJiffiesField> Fields, bool bFirstRun)
{
#if JIFFIES_DEV_LOG
	RunId = FGuid::NewGuid();
	NextPlace = 0;
	RunEvents.Reset();
	Record(Event, Fields);
	if (bFirstRun)
	{
		Record(TEXT("first_run_started"), {});
	}
	RecordHardware();
#endif
}

void UJiffiesAnalyticsSubsystem::EndRun()
{
	RunId.Invalidate();
}

void UJiffiesAnalyticsSubsystem::RecordHardware()
{
	Record(TEXT("hardware"), {
		{ TEXT("gpu"), FPlatformMisc::GetPrimaryGPUBrand() },
		{ TEXT("ram_gb"), FString(JiffiesAnalytics::MemoryBucket(FPlatformMemory::GetConstants().TotalPhysicalGB)) },
		{ TEXT("quality"), FString(PresetName()) } });
}

void UJiffiesAnalyticsSubsystem::Record(const TCHAR* Event, TConstArrayView<FJiffiesField> Fields)
{
#if JIFFIES_DEV_LOG
	if (!IsInRun())
	{
		return;
	}
	const TSharedRef<FJsonObject> Object = MakeObject({
		{ TEXT("event_id"), FGuid::NewGuid().ToString(EGuidFormats::DigitsWithHyphensLower) },
		{ TEXT("schema_version"), SchemaVersion },
		{ TEXT("name"), FString(Event) },
		{ TEXT("run_id"), RunId.ToString(EGuidFormats::DigitsWithHyphensLower) },
		{ TEXT("seq"), NextPlace++ },
		{ TEXT("build"), JiffiesAnalytics::GetBuild() } });
	Object->SetObjectField(TEXT("fields"), MakeObject(Fields));
	RunEvents.Add(Print(Object));
	JiffiesAnalytics::WriteLine(TEXT("events"), RunEvents.Last());
#endif
}
