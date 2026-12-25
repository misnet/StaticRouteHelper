# StaticRouteHelper 2.4.1 · misnet fork

English · [简体中文](./README_CN.md) · [Releases](https://github.com/misnet/StaticRouteHelper/releases)

This unofficial fork is maintained by misnet and based on Derek Jing’s [StaticRouteHelper](https://github.com/jdjingdian/StaticRouteHelper) 2.4.0. The original macOS app manages IPv4 static routes, lets you choose a gateway or interface, and displays the system routing table.

## What changed in 2.4.1

- **Group controls.** Right-click a custom group and choose **Active** or **Deactive**. A rule shared by several groups has the same state in all of them.
- **Mainland China IPv4 routing.** Specify a local gateway or follow a selected interface’s gateway. Review how many routes will be added, kept, skipped or removed. Stop a batch at any time and sync the remaining changes later.
- **Route verification.** The system table displays CIDR prefixes and includes managed mainland routes in **My Routes Only**. Rules with the same network address and different prefix lengths are checked separately.
- **Helper recovery.** Connection checks and timeouts detect an unresponsive Helper after an upgrade. Follow the recovery prompt to register it again.
- **Attribution and updates.** About identifies the original author and the fork maintainer. Get app updates manually from this fork’s releases. The IPv4 list updates independently.

## Install and use

Requires macOS 12 or later. **Groups and mainland routing require macOS 14 or later.** This fork shares the original app and Helper identifiers, settings and background service. Install only one edition at a time.

1. Quit the previous version and place the built `Static Router.app` in Applications. Local builds use ad hoc signing and have no Apple notarization.
2. Open **Settings → General** to install or check the Helper. Allow the background item in System Settings if prompted.
3. For mainland routing, open **Groups → Mainland China**, enter a gateway or select **Follow interface**, then choose **Review and Enable**. Review the plan, select **Apply** and check **System → Route Table**.

Routing is off by default. The default route and IPv6 stay unchanged. Existing matching prefixes and ranges covered by manual rules are skipped. More specific routes keep priority. Turning routing off removes only matching entries added by this feature and preserves entries taken over by active manual rules. Turn it off before changing the gateway and enable it again after restarting your Mac.

The offline list uses IPv4 allocations and assignments marked CN in [APNIC statistics](https://ftp.apnic.net/apnic/stats/apnic/delegated-apnic-latest). Registration may differ from physical location. Update manually or opt in to daily checks and sync while the app runs. See [APNIC’s conditions of use](https://ftp.apnic.net/apnic/stats/apnic/README.TXT).

## Build from source

Open `StaticRouteHelper.xcodeproj` in Xcode and choose the `Static Router` scheme, or run this command from the repository root.

```sh
xcodebuild -project StaticRouteHelper.xcodeproj -scheme "Static Router" -configuration Release build
```

On macOS 14 or later, run `scripts/test-mainland-routing.sh` to test with simulated routes. Administrator privileges are unnecessary.

## License and credits

Original project copyright © 2021, Derek Jing. This fork and its documentation were modified and are maintained by misnet under the [Apache License 2.0](./LICENSE). See [third-party notices](./Resources/ThirdPartyNotices.txt) for dependencies and data sources.
