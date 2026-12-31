// SPDX-License-Identifier: MIT

// The refusal of a redirect that leaves https.
//
// The tests give the fetcher the headers an engine backend would, with no
// network. They cannot show that an engine reports a redirect's headers, nor
// that the cancel lands before the engine sends the next request.
//
// unverified: no UE env. No Unreal Engine runtime exists in this environment
// or in CI, so these automation tests have never been compiled or run.

#include "CoreMinimal.h"
#include "HAL/CriticalSection.h"
#include "Interfaces/IHttpRequest.h"
#include "Interfaces/IHttpResponse.h"
#include "Misc/AutomationTest.h"
#include "Misc/ScopeLock.h"

#include "ConfeatureLogger.h"
#include "Internal/ConfigFetcher.h"
#include "Internal/SdkKey.h"

IMPLEMENT_SIMPLE_AUTOMATION_TEST(FConfeatureRedirectSchemeTest, "Confeature.Redirect.Scheme",
	EAutomationTestFlags::EditorContext | EAutomationTestFlags::ClientContext
		| EAutomationTestFlags::ServerContext | EAutomationTestFlags::CommandletContext
		| EAutomationTestFlags::SmokeFilter)

IMPLEMENT_SIMPLE_AUTOMATION_TEST(FConfeatureRedirectGuardTest, "Confeature.Redirect.Guard",
	EAutomationTestFlags::EditorContext | EAutomationTestFlags::ClientContext
		| EAutomationTestFlags::ServerContext | EAutomationTestFlags::CommandletContext
		| EAutomationTestFlags::EngineFilter)

namespace
{
	constexpr const TCHAR* RedirectTestKey
		= TEXT("configcat-sdk-1/FAKEfixtureKeyNotRea01/FAKEfixtureKeyNotRea02");

	class FRedirectTestLogger final : public IConfeatureLogger
	{
	public:
		virtual void Log(EConfeatureLogLevel /*Level*/, const FString& Message) override
		{
			FScopeLock Guard(&Mutex);
			Lines.Add(Message);
		}

		TArray<FString> Snapshot() const
		{
			FScopeLock Guard(&Mutex);
			return Lines;
		}

	private:
		mutable FCriticalSection Mutex;
		TArray<FString> Lines;
	};

	// Fetches from `BaseUrl` while the backend reports one `Location` header
	// for each hop, then ends the request without a response.
	Confeature::Internal::FFetchResult FetchThroughHops(
		const TCHAR* BaseUrl, const TArray<FString>& Hops, const TSharedRef<FRedirectTestLogger>& Logger)
	{
		using namespace Confeature::Internal;
		FConfigFetcher Fetcher(RedirectTestKey, TEXT("0.0.0-redirect-test"), BaseUrl, /*TimeoutSeconds=*/60, Logger);
		FFetchTestHooks Hooks;
		Hooks.ProcessRequest = [Hops](const TSharedRef<IHttpRequest, ESPMode::ThreadSafe>& Request) -> bool
		{
			for (const FString& Hop : Hops)
			{
				Request->OnHeaderReceived().ExecuteIfBound(Request, TEXT("location"), Hop);
			}
			Request->OnProcessRequestComplete().ExecuteIfBound(Request, FHttpResponsePtr(), false);
			return true;
		};
		Fetcher.SetTestHooks(MoveTemp(Hooks));
		return Fetcher.FetchSync(FString());
	}
}

bool FConfeatureRedirectSchemeTest::RunTest(const FString& /*Parameters*/)
{
	using namespace Confeature::Internal;

	TestTrue(TEXT("https"), IsHttpsUrl(TEXT("https://cdn.example/x")));
	TestTrue(TEXT("upper-case https"), IsHttpsUrl(TEXT("HTTPS://cdn.example/x")));
	TestFalse(TEXT("http"), IsHttpsUrl(TEXT("http://cdn.example/x")));
	TestFalse(TEXT("a longer scheme"), IsHttpsUrl(TEXT("httpsx://cdn.example/x")));
	TestFalse(TEXT("no scheme"), IsHttpsUrl(TEXT("cdn.example/x")));
	TestFalse(TEXT("empty"), IsHttpsUrl(FString()));

	TestTrue(TEXT("https to https"), IsRedirectTargetHttps(true, TEXT("https://other.example/x")));
	TestFalse(TEXT("https to http"), IsRedirectTargetHttps(true, TEXT("http://cdn.example/x")));
	TestFalse(TEXT("https to upper-case HTTP"), IsRedirectTargetHttps(true, TEXT(" HTTP://cdn.example/x")));
	TestFalse(TEXT("https to ftp"), IsRedirectTargetHttps(true, TEXT("ftp://cdn.example/x")));
	TestTrue(TEXT("https to a path"), IsRedirectTargetHttps(true, TEXT("/x?next=http://cdn.example")));
	TestTrue(TEXT("https to a scheme-relative URL"), IsRedirectTargetHttps(true, TEXT("//other.example/x")));
	TestFalse(TEXT("http to a path"), IsRedirectTargetHttps(false, TEXT("/x")));
	TestTrue(TEXT("http to https"), IsRedirectTargetHttps(false, TEXT("https://cdn.example/x")));
	return true;
}

bool FConfeatureRedirectGuardTest::RunTest(const FString& /*Parameters*/)
{
	using namespace Confeature::Internal;

	struct FScenario
	{
		const TCHAR* Name;
		const TCHAR* BaseUrl;
		TArray<FString> Hops;
		const TCHAR* WantError;
	};
	const FScenario Scenarios[] = {
		{TEXT("https to http"), TEXT("https://cdn.example"), {TEXT("http://cdn.example/x")},
			FetchError::InsecureRedirect},
		{TEXT("https to https to http"), TEXT("https://cdn.example"),
			{TEXT("https://other.example/x"), TEXT("/y"), TEXT("http://cdn.example/x")}, FetchError::InsecureRedirect},
		{TEXT("upper-case schemes"), TEXT("HTTPS://cdn.example"), {TEXT("HTTP://cdn.example/x")},
			FetchError::InsecureRedirect},
		{TEXT("https to https"), TEXT("https://cdn.example"), {TEXT("https://other.example/x")},
			FetchError::TransportFailed},
		{TEXT("configured http"), TEXT("http://cdn.example"), {TEXT("http://other.example/x")},
			FetchError::TransportFailed},
	};

	for (const FScenario& Scenario : Scenarios)
	{
		const TSharedRef<FRedirectTestLogger> Logger = MakeShared<FRedirectTestLogger>();
		const FFetchResult Result = FetchThroughHops(Scenario.BaseUrl, Scenario.Hops, Logger);

		TestTrue(FString::Printf(TEXT("%s: failed"), Scenario.Name), Result.Status == EFetchStatus::Failed);
		TestFalse(FString::Printf(TEXT("%s: no config"), Scenario.Name), Result.Body.IsValid());
		TestEqual(FString::Printf(TEXT("%s: reason"), Scenario.Name), Result.Error, FString(Scenario.WantError));
		// The whole line, so neither the key nor the redirect target is in it.
		const TArray<FString> Lines = Logger->Snapshot();
		TestEqual(FString::Printf(TEXT("%s: one log line"), Scenario.Name), Lines.Num(), 1);
		if (Lines.Num() == 1)
		{
			TestEqual(FString::Printf(TEXT("%s: the log line"), Scenario.Name), Lines[0],
				FString::Printf(TEXT("ConfigFetcher: %s (sdkKey=%s)"), Scenario.WantError,
					*RedactSdkKey(RedirectTestKey)));
		}
	}
	return true;
}
