# MAG portal pages

The files in this directory are the pages a MAG / Ministra set-top box loads at `http://host:port/c/`
(or at the address of an access code of type "MAG portal").

- Source: Ministra (Stalker Middleware) 5.6.10 client as maintained in XC_VM by Vateron Media,
  https://github.com/Vateron-Media/XC_VM, directory `src/Ministra`,
  commit `2c28258dcbd9e0c67293713d63de324d7e3552db`.
- Licence: GNU Affero General Public License v3.0 (same as NexPanel), see `../LICENSE`.
- `JsHttpRequest.js`: Dmitry Koterov, http://en.dklab.ru/lib/JsHttpRequest/, LGPL.

Changes made for NexPanel:

- The server side of XC_VM (`*.php`) is not included: NexPanel answers the portal itself (`panel/src/np_mag.erl`).
- The `xc_vm` theme is not included; the themes are `default`, `emerald`, `cappuccino`, `digital` and `ocean_blue`
  (Settings > MAG & Enigma2 > Portal theme).
- `index.html`: debug logging is off by default (open the portal with `?debug` to turn it on).
