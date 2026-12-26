#include "JiffiesAnalytics.h"

#if WITH_DEV_AUTOMATION_TESTS
#include "Dom/JsonObject.h"
#include "Engine/GameInstance.h"
#include "HAL/FileManager.h"
#include "Misc/AutomationTest.h"
#include "Misc/Paths.h"
#include "Serialization/JsonReader.h"
#include "Serialization/JsonSerializer.h"

IMPLEMENT_SIMPLE_AUTOMATION_TEST(FJiffiesEventsTest, "UnrealJiffies.Analytics.Events",
	EAutomationTestFlags::EditorContext | EAutomationTestFlags::EngineFilter)

bool FJiffiesEventsTest::RunTest(const FString&)
{
	const FString File = FGuid::NewGuid().ToString();
	JiffiesAnalytics::WriteLine(*File, TEXT("{}"));
	TArray<FString> Logs;
	IFileManager::Get().FindFiles(Logs, *(FPaths::ProjectSavedDir() / TEXT("Analytics") / (File + TEXT("-*.jsonl"))), true, false);
	TestTrue(TEXT("Automation keeps synthetic data out of play logs"), Logs.IsEmpty());

	auto* Analytics = NewObject<UJiffiesAnalyticsSubsystem>(NewObject<UGameInstance>());
	Analytics->Record(TEXT("early"));
	TestTrue(TEXT("No events before a run"), Analytics->GetRunEvents().IsEmpty());

	Analytics->BeginRun(TEXT("start"), {}, true);
	Analytics->Record(TEXT("end"), {
		{ TEXT("cause"), TEXT("done") }, { TEXT("seconds"), 12.34f },
		{ TEXT("ok"), true }, { TEXT("counts"), TArray<int32>{ 1, 2 } } });
	Analytics->EndRun();
	Analytics->Record(TEXT("late"));
	const TArray<FString>& Lines = Analytics->GetRunEvents();
	const TCHAR* Names[] = { TEXT("start"), TEXT("first_run_started"), TEXT("hardware"), TEXT("end") };
	if (!TestEqual(TEXT("Only events inside the run"), Lines.Num(), int32(UE_ARRAY_COUNT(Names))))
	{
		return false;
	}
	TSet<FString> Ids;
	FString Run;
	TSharedPtr<FJsonObject> Event;
	for (int32 Index = 0; Index < Lines.Num(); ++Index)
	{
		if (!TestTrue(TEXT("JSON"), FJsonSerializer::Deserialize(TJsonReaderFactory<>::Create(Lines[Index]), Event)))
		{
			return false;
		}
		if (Index == 0) Run = Event->GetStringField(TEXT("run_id"));
		TestEqual(TEXT("Run"), Event->GetStringField(TEXT("run_id")), Run);
		TestEqual(TEXT("Place"), int32(Event->GetNumberField(TEXT("seq"))), Index);
		TestEqual(TEXT("Schema"), int32(Event->GetNumberField(TEXT("schema_version"))), 1);
		TestEqual(TEXT("Name"), Event->GetStringField(TEXT("name")), FString(Names[Index]));
		TestEqual(TEXT("Build"), Event->GetStringField(TEXT("build")), JiffiesAnalytics::GetBuild());
		Ids.Add(Event->GetStringField(TEXT("event_id")));
	}
	TestEqual(TEXT("Unique events"), Ids.Num(), Lines.Num());
	const auto Fields = Event->GetObjectField(TEXT("fields"));
	TestEqual(TEXT("Text"), Fields->GetStringField(TEXT("cause")), FString(TEXT("done")));
	TestEqual(TEXT("Rounded seconds"), Fields->GetNumberField(TEXT("seconds")), 12.3);
	TestTrue(TEXT("Boolean"), Fields->GetBoolField(TEXT("ok")));
	TestEqual(TEXT("Integer array"), Fields->GetArrayField(TEXT("counts")).Num(), 2);

	Analytics->BeginRun(TEXT("start"));
	if (!TestEqual(TEXT("New run"), Lines.Num(), 2) ||
		!FJsonSerializer::Deserialize(TJsonReaderFactory<>::Create(Lines[0]), Event)) return false;
	TestNotEqual(TEXT("Fresh run ID"), Event->GetStringField(TEXT("run_id")), Run);
	TestEqual(TEXT("Sequence resets"), int32(Event->GetNumberField(TEXT("seq"))), 0);
	return true;
}

IMPLEMENT_SIMPLE_AUTOMATION_TEST(FJiffiesStatsTest, "UnrealJiffies.Analytics.Stats",
	EAutomationTestFlags::EditorContext | EAutomationTestFlags::EngineFilter)

bool FJiffiesStatsTest::RunTest(const FString&)
{
	FJiffiesFrameStats Stats;
	TestEqual(TEXT("Empty sample"), Stats.GetRate(0.5f), 0);
	for (int32 Frame = 0; Frame < 980; ++Frame) Stats.Add(1.f / 60.f);
	for (int32 Frame = 0; Frame < 20; ++Frame) Stats.Add(0.125f);
	TestTrue(TEXT("Median rate"), FMath::Abs(Stats.GetRate(0.5f) - 60) <= 1);
	TestTrue(TEXT("1% low"), FMath::Abs(Stats.GetRate(0.01f) - 8) <= 1);
	TestEqual(TEXT("Hitches"), Stats.GetHitches(), 20);
	TestEqual(TEXT("Run count"), FString(JiffiesAnalytics::RunCountBucket(5)), FString(TEXT("4-10")));
	TestEqual(TEXT("Time"), FString(JiffiesAnalytics::TimeBucket(60.f)), FString(TEXT("1-3")));
	TestEqual(TEXT("Memory"), FString(JiffiesAnalytics::MemoryBucket(16)), FString(TEXT("9-16")));
	return true;
}
#endif
