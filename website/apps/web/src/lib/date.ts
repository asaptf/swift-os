// SPDX-License-Identifier: Apache-2.0

/** "4 Jun 2026", or an empty string without a date. */
export const formatDate = (iso?: string) =>
	iso ? new Date(iso).toLocaleDateString('en-GB', { day: 'numeric', month: 'short', year: 'numeric', timeZone: 'UTC' }) : '';
