// No CSSOM or stylesheet parsing in detached documents.
export function parse() { throw Error('Stylesheets are unavailable'); }
