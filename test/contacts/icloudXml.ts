/** What iCloud answers, as XML. No test framework here: the HTTP fake runs these too. */

export const ROOT = 'https://contacts.icloud.com/';
export const PRINCIPAL = 'https://contacts.icloud.com/123456/principal/';
export const HOME = 'https://p42-contacts.icloud.com/123456/carddav/';
export const BOOK = `${HOME}card/`;
/** iCloud writes the home with an explicit port; URL parsing drops it. */
const HOME_HREF = 'https://p42-contacts.icloud.com:443/123456/carddav/';

export const multistatus = (inner: string) =>
  `<?xml version="1.0" encoding="UTF-8"?>
<multistatus xmlns="DAV:" xmlns:card="urn:ietf:params:xml:ns:carddav">${inner}</multistatus>`;

const ok = (prop: string) =>
  `<propstat><prop>${prop}</prop><status>HTTP/1.1 200 OK</status></propstat>`;

export const principalResponse = multistatus(
  `<response><href>/</href>${ok('<current-user-principal><href>/123456/principal/</href></current-user-principal>')}</response>`,
);

export const homeResponse = multistatus(
  `<response><href>/123456/principal/</href>${ok(`<card:addressbook-home-set><href xmlns="DAV:">${HOME_HREF}</href></card:addressbook-home-set>`)}</response>`,
);

export const addressBooksResponse = multistatus(`
<response>
  <href>/123456/carddav/</href>
  ${ok('<resourcetype><collection/></resourcetype>')}
</response>
<response>
  <href>/123456/carddav/card/</href>
  ${ok('<resourcetype><collection/><card:addressbook/></resourcetype><displayname>card</displayname>')}
</response>`);

/** Escaped the way iCloud does it: markup characters, plus every CR as `&#13;`. */
const escape = (s: string) =>
  s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/\r/g, '&#13;');

export const cardsResponse = (cards: Record<string, string>, etags: Record<string, string> = {}) =>
  multistatus(
    Object.entries(cards)
      .map(
        ([href, vcf]) =>
          `<response><href>${href}</href>${ok(`<getetag>${escape(etags[href] ?? '"etag-1"')}</getetag><card:address-data>${escape(vcf)}</card:address-data>`)}</response>`,
      )
      .join(''),
  );

/** Depth 1 PROPFIND of the address book: itself plus one member per card. */
export const membersResponse = (names: string[]) =>
  multistatus(
    `<response><href>/123456/carddav/card/</href>${ok('<resourcetype><collection/><card:addressbook/></resourcetype><getetag>"ctag"</getetag>')}</response>` +
      names
        .map(
          (name) =>
            `<response><href>/123456/carddav/card/${name}</href>${ok('<resourcetype/><getetag>"etag-1"</getetag>')}</response>`,
        )
        .join(''),
  );
