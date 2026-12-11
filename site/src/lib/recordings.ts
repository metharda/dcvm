import data from '../data/recordings.json';

export type Recording = {
  id: string;
  tab?: string;
  title: string;
  blurb: string;
  commands: string[];
  caption: string;
  media: boolean;
};

export const recordings: Recording[] = data;

export function findRecording(id: string): Recording {
  const found = recordings.find((r) => r.id === id);
  if (!found) throw new Error(`recordings.json has no recording "${id}"`);
  return found;
}
