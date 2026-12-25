# StaticRouteHelper 2.4.2 · misnet fork

English · [简体中文](./README_CN.md) · [Releases](https://github.com/misnet/StaticRouteHelper/releases)

This unofficial fork is maintained by misnet and based on Derek Jing’s [StaticRouteHelper](https://github.com/jdjingdian/StaticRouteHelper) 2.4.0. The original macOS app manages IPv4 static routes, lets you choose a gateway or interface, and displays the system routing table.

## Split DNS in 2.4.2

1. In **Groups → Split DNS**, follow an interface or enter a primary IPv4 DNS server and an optional secondary. Follow mode checks that the system routes DNS queries through the selected interface.
2. Add domains individually or paste or import up to 256 domains from UTF-8 text, one per line. Use ASCII or Punycode without wildcards. Each domain covers its subdomains, so a selected parent still covers a disabled child.
3. Choose **Compare** to query the system resolver and the selected servers. Check the mainland prefix and route for each IPv4 answer. Review the changes, apply them, then use **Check Routes** to verify the system result.

### CNAME discovery

CDNs often point one hostname to another. When following an alias outside the original domain, macOS may use the VPN’s DNS server. By default, saving new, edited or imported domains checks for aliases using the selected servers. You can turn this off before saving. **Compare** and **Check Routes** also show aliases. For a rule covering `example.com`, test the actual hostname, such as `img.example.com`. The parent can return a different result.

- **If the route is correct, no change is needed.** Otherwise, open **CNAME Discovery → Choose Aliases**. The first uncovered name is selected by default. Choose **Add to Draft**. Only selected full names are added. Shared CDN aliases can affect other sites.
- **Covered refers to the draft.** If split DNS is already on, choose **Review Sync → Apply**. Check **Active DNS** and **Show applied domains** at the top of the page, then run **Check Routes** for the original hostname. Adding an alias to the draft or selecting another interface leaves the system configuration unchanged until you apply it.
- Click the link icon beside an alias to see its sources. Disabling a source pauses its exclusive aliases. Deleting or renaming a source lists aliases that would lose their last source. Aliases with other sources and manual rules stay in place. Apply the draft to change system settings.
- **Check daily** is off by default. When enabled, the running app checks active sources and previously checked subdomains at most once every 24 hours while the draft matches the applied settings. It flags changes on the page and leaves rule updates to you. The selected DNS servers and the system resolver may return different answers, so verify the system route.

### Operational notes

Split DNS is off by default. The Helper writes per-domain files in `/etc/resolver` for all users. They persist after quitting or restarting. Follow mode updates only while the app runs and keeps the last settings if the interface disconnects or the path changes to another interface. **Turn off split DNS before removing the app or the Helper.** Conflicting files block changes. Only unmodified files owned by this feature are removed.

DNS settings do not add IP routes. Enable mainland IPv4 routing separately and re-enable it after a restart. VPNs, caches, proxies, browser DNS and IPv6 may affect actual connections. If an older Helper does not support split DNS, reinstall or re-register it in **Settings → General**.

## What changed in 2.4.1

- **Group controls.** Right-click a custom group and choose **Active** or **Deactive**. A rule shared by several groups has the same state in all of them.
- **Mainland China IPv4 routing.** Specify a local gateway or follow a selected interface’s gateway. Review how many routes will be added, kept, skipped or removed. Stop a batch at any time and sync the remaining changes later.
- **Route verification.** The system table displays CIDR prefixes and includes managed mainland routes in **My Routes Only**. Rules with the same network address and different prefix lengths are checked separately.
- **Helper recovery.** Connection checks and timeouts detect an unresponsive Helper after an upgrade. Follow the recovery prompt to register it again.
- **Attribution and updates.** About identifies the original author and the fork maintainer. Get app updates manually from this fork’s releases. The IPv4 list updates independently.

## Install and use

Requires macOS 12 or later. **Groups, mainland routing and split DNS require macOS 14 or later.** This fork shares the original app and Helper identifiers, settings and background service. Install only one edition at a time.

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

On macOS 14 or later, run `scripts/test-mainland-routing.sh` and `scripts/test-dns.sh` with simulated routes and temporary files. Administrator privileges are unnecessary.

## License and credits

Original project copyright © 2021, Derek Jing. This fork and its documentation were modified and are maintained by misnet under the [Apache License 2.0](./LICENSE). See [third-party notices](./Resources/ThirdPartyNotices.txt) for dependencies and data sources.
