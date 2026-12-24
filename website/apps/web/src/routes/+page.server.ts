import type { PageServerLoad } from './$types';
import transcript from '../../../../../docs/assets/boot.log?raw';
import { homeLog, pick } from '$lib/content/boot-evidence';
import { getHome } from '$lib/server/content';

export const load: PageServerLoad = async ({ fetch }) => {
	return { home: await getHome(fetch), log: pick(transcript, homeLog) };
};
