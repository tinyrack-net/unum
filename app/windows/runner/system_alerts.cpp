#include <windows.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <winrt/Windows.Data.Xml.Dom.h>
#include <winrt/Windows.UI.Notifications.h>

// The plugin owns COM activation. Send through WinRT so the toast has a
// nonempty group: unpackaged History.Remove(tag, group, id) requires it.
void RegisterSystemAlerts(flutter::BinaryMessenger* messenger) {
  using namespace winrt::Windows::UI::Notifications;
  using Value = flutter::EncodableValue;
  flutter::MethodChannel<Value> channel(messenger, "net.tinyrack.unum/alerts",
                                       &flutter::StandardMethodCodec::GetInstance());
  channel.SetMethodCallHandler([](const flutter::MethodCall<Value>& call,
                                  std::unique_ptr<flutter::MethodResult<Value>> result) {
    try {
      if (call.method_name() == "allowed") {
        const auto id = winrt::to_hstring(std::get<std::string>(*call.arguments()));
        const auto notifier = ToastNotificationManager::CreateToastNotifier(id);
        try {
          result->Success(Value(notifier.Setting() == NotificationSetting::Enabled));
        } catch (const winrt::hresult_error& error) {
          // Until the first Show, Windows can have no settings row for a
          // newly registered AUMID. Show still enforces the OS policy.
          if (error.code().value != HRESULT_FROM_WIN32(ERROR_NOT_FOUND)) throw;
          result->Success(Value(true));
        }
      } else if (call.method_name() == "show") {
        const auto& args = std::get<flutter::EncodableList>(*call.arguments());
        const auto id = winrt::to_hstring(std::get<std::string>(args.at(0)));
        const auto tag = winrt::to_hstring(std::get<std::string>(args.at(1)));
        winrt::Windows::Data::Xml::Dom::XmlDocument xml;
        xml.LoadXml(L"<toast><visual><binding template='ToastGeneric'>"
                    L"<text/><text/></binding></visual></toast>");
        xml.DocumentElement().SetAttribute(L"launch", tag);
        const auto texts = xml.GetElementsByTagName(L"text");
        for (uint32_t i = 0; i < 2; ++i) {
          texts.Item(i).InnerText(winrt::to_hstring(std::get<std::string>(args.at(i + 2))));
        }
        ToastNotification toast(xml);
        toast.Tag(tag);
        toast.Group(L"activity");
        ToastNotificationManager::CreateToastNotifier(id).Show(toast);
        result->Success();
      } else if (call.method_name() == "dismiss") {
        const auto& args = std::get<flutter::EncodableList>(*call.arguments());
        const auto id = winrt::to_hstring(std::get<std::string>(args.at(0)));
        const auto tag = winrt::to_hstring(std::get<std::string>(args.at(1)));
        ToastNotificationManager::History().Remove(tag, L"activity", id);
        result->Success();
      } else {
        result->NotImplemented();
      }
    } catch (const winrt::hresult_error& error) {
      result->Error("notifications", winrt::to_string(error.message()));
    }
  });
}
