// Gameplay events, and the files they are written to.
//
// Nothing here is sent anywhere. Development and playtest builds append the events to
// Saved/Analytics, each line in the form an endpoint would take, and other builds record nothing.
//
// An event must not lead to the player or to their other runs. It carries a random ID made for its
// run and its place in that run, and nothing that comes from the save, the account or the machine
// beyond the coarse hardware event. Only add fields. Never rename one or change what it means.

#pragma once

#include "CoreMinimal.h"
#include "Subsystems/GameInstanceSubsystem.h"
#include "JiffiesAnalytics.generated.h"

class FJsonValue;

/** Set for a playtest build, with -ProjectDefine:JIFFIES_PLAYTEST=1. This enables local events in Shipping. */
#ifndef JIFFIES_PLAYTEST
#define JIFFIES_PLAYTEST 0
#endif

/** Whether this build writes events and the development log. */
#define JIFFIES_DEV_LOG (!UE_BUILD_SHIPPING || JIFFIES_PLAYTEST)

/** One named value of an event or a log line. */
struct UNREALJIFFIES_API FJiffiesField
{
	FJiffiesField(const TCHAR* InName, int32 Number);
	FJiffiesField(const TCHAR* InName, float Number);
	FJiffiesField(const TCHAR* InName, bool bValue);
	FJiffiesField(const TCHAR* InName, const FString& Text);
	FJiffiesField(const TCHAR* InName, const TCHAR* Text) : FJiffiesField(InName, FString(Text)) {}
	FJiffiesField(const TCHAR* InName, const TArray<int32>& Numbers);

	FString Name;
	TSharedPtr<FJsonValue> Value;
};

namespace JiffiesAnalytics
{
	UNREALJIFFIES_API const TCHAR* RunCountBucket(int32 Runs);
	UNREALJIFFIES_API const TCHAR* TimeBucket(float Seconds);
	UNREALJIFFIES_API const TCHAR* MemoryBucket(uint32 Gigabytes);

	/** This build's version. */
	UNREALJIFFIES_API FString GetBuild();

	/** Appends a line of JSON to a file of the day in Saved/Analytics. Does nothing without JIFFIES_DEV_LOG. */
	UNREALJIFFIES_API void WriteLine(const TCHAR* File, const FString& Json);
	UNREALJIFFIES_API FString ToJson(TConstArrayView<FJiffiesField> Fields);
}

/** Frame times, in steps fine enough for a median and a 1% low. */
struct UNREALJIFFIES_API FJiffiesFrameStats
{
	void Add(float Seconds);
	int32 GetFrames() const { return Frames; }
	int32 GetHitches() const { return Hitches; }
	/** The frame rate that this share of the frames, the slowest first, stays under or at. */
	int32 GetRate(float SlowestShare) const;

	/** A frame at least this long is a hitch. */
	static constexpr float HitchSeconds = 0.1f;

private:
	static constexpr float StepSeconds = 0.00025f;
	static constexpr int32 Steps = 1000;
	/** Frames by length. The last step takes everything longer. */
	TArray<int32> Counts;
	int32 Frames = 0;
	int32 Hitches = 0;
};

UCLASS()
class UNREALJIFFIES_API UJiffiesAnalyticsSubsystem : public UGameInstanceSubsystem
{
	GENERATED_BODY()

public:
	static UJiffiesAnalyticsSubsystem* Get(const UObject* WorldContext);

	/** Start with a game-supplied event, then optional first-run and hardware events. */
	void BeginRun(const TCHAR* Event, TConstArrayView<FJiffiesField> Fields = {}, bool bFirstRun = false);
	/** Forgets the run's ID. */
	void EndRun();
	bool IsInRun() const { return RunId.IsValid(); }

	/** Records an event of the run. Does nothing outside one. */
	void Record(const TCHAR* Event, TConstArrayView<FJiffiesField> Fields = {});

	/** The lines recorded this run, or in the last one. */
	const TArray<FString>& GetRunEvents() const { return RunEvents; }

private:
	void RecordHardware();

	/** Random for each run. Never derived from the save or the machine. */
	FGuid RunId;
	int32 NextPlace = 0;
	TArray<FString> RunEvents;
};
